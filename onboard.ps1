<#
.SYNOPSIS
  Hotel EKS + Hybrid DR 원클릭 온보딩 스크립트 (teamcloud03)
.DESCRIPTION
  새 Windows PC에서 가이드 0~7단계를 한 번에 자동 구성합니다.
  1. 필수 도구 설치 (Git, Terraform, AWS CLI, kubectl, OpenSSH Client)
  2. teamcloud03 저장소 클론 및 C:\hotel-config, SSH 키 생성
  3. AWS 자격 증명 설정 및 계정 검증
  4. C:\hotel-config\terraform.tfvars 생성 (ACM ARN·vmrun·.vmx 경로 자동 탐지 + vmware_ssh_user="root")
  5. GitHub OIDC Provider + IAM Role (신/구 sub 패턴 병합) + aws-config.json 생성
  6. S3 원격 백엔드 및 backend.hcl 생성
  7. Self-Hosted Runner 다운로드·등록(hotel-<user>) 및 즉시 실행
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\onboard.ps1
#>

[CmdletBinding()]
param(
    [string]$RepoOwner  = 'iamtaewon1993',
    [string]$RepoName   = 'teamcloud03',
    [string]$RepoDir    = 'C:\hotel-infra-teamcloud03',
    [string]$ConfigDir  = 'C:\hotel-config',
    [string]$RunnerDir  = 'C:\actions-runner-teamcloud03',
    [string]$AwsRegion  = 'ap-northeast-2',
    [string]$RoleName   = 'GitHubActions-Terraform-Role',
    [switch]$SkipRunnerStart
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoUrl   = "https://github.com/$RepoOwner/$RepoName"

# ==============================================================================
# Helper Functions
# ==============================================================================
function Write-Step([string]$Title) {
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host " $Title" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
}

function Write-Ok([string]$Msg)   { Write-Host "[OK]   $Msg" -ForegroundColor Green }
function Write-Info([string]$Msg) { Write-Host "[INFO] $Msg" -ForegroundColor Gray }
function Write-Warn([string]$Msg) { Write-Host "[WARN] $Msg" -ForegroundColor Yellow }

function Refresh-Path {
    $paths = @(
        $env:Path,
        [Environment]::GetEnvironmentVariable('Path', 'Machine'),
        [Environment]::GetEnvironmentVariable('Path', 'User'),
        'C:\hotel-tools',
        "$env:ProgramFiles\Amazon\AWSCLIV2",
        "$env:ProgramFiles\Git\cmd",
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links",
        "$env:SystemRoot\System32\OpenSSH"
    )
    $env:Path = (($paths -join ';') -split ';' | Where-Object { $_ } | Select-Object -Unique) -join ';'
}

function Add-ToMachinePath([string]$Dir) {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $parts = @($machinePath -split ';' | Where-Object { $_ })
    if ($parts -notcontains $Dir) {
        $newPath = (@($parts) + $Dir) -join ';'
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'Machine')
    }
    Refresh-Path
}

function Find-Exe([string]$Name) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Run-Native {
    param(
        [Parameter(Mandatory=$true)][string]$Exe,
        [string[]]$Arguments = @(),
        [switch]$IgnoreExitCode
    )
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Exe @Arguments | Out-Host
        $code = [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    if (-not $IgnoreExitCode -and $code -ne 0) {
        throw "명령 실행 실패 (exit $code): $Exe $($Arguments -join ' ')"
    }
    return $code
}

function Run-NativeCapture {
    param(
        [Parameter(Mandatory=$true)][string]$Exe,
        [string[]]$Arguments = @()
    )
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = (& $Exe @Arguments 2>&1 | Out-String)
        $code = [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    return [PSCustomObject]@{ ExitCode = $code; Output = $out.Trim() }
}

function Install-DirectFallback([string]$ExeName) {
    $toolsDir = 'C:\hotel-tools'
    New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null

    switch ($ExeName.ToLowerInvariant()) {
        'terraform.exe' {
            Write-Info "HashiCorp 공식 배포 서버에서 Terraform 최신 버전을 직접 다운로드 중..."
            $meta = Invoke-RestMethod -Uri 'https://checkpoint-api.hashicorp.com/v1/check/terraform' -Headers @{ 'User-Agent' = 'hotel-onboard-ps1' } -TimeoutSec 20
            $ver  = $meta.current_version
            if (-not $ver) { throw "Terraform 최신 버전 조회에 실패했습니다." }
            $url     = "https://releases.hashicorp.com/terraform/${ver}/terraform_${ver}_windows_amd64.zip"
            $zipPath = Join-Path $env:TEMP "terraform_${ver}.zip"
            Invoke-WebRequest -Uri $url -OutFile $zipPath
            Expand-Archive -Path $zipPath -DestinationPath $toolsDir -Force
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            Add-ToMachinePath $toolsDir
            return $true
        }
        'kubectl.exe' {
            Write-Info "Kubernetes 공식 배포 서버에서 kubectl 최신 안정 버전을 직접 다운로드 중..."
            $ver = (Invoke-WebRequest -Uri 'https://dl.k8s.io/release/stable.txt' -UseBasicParsing -TimeoutSec 20).Content.Trim()
            if (-not $ver) { throw "kubectl 최신 버전 조회에 실패했습니다." }
            $url = "https://dl.k8s.io/release/${ver}/bin/windows/amd64/kubectl.exe"
            Invoke-WebRequest -Uri $url -OutFile (Join-Path $toolsDir 'kubectl.exe')
            Add-ToMachinePath $toolsDir
            return $true
        }
        'aws.exe' {
            Write-Info "AWS 공식 MSI 설치 파일(AWSCLIV2.msi)을 직접 다운로드·설치 중..."
            $msiPath = Join-Path $env:TEMP 'AWSCLIV2.msi'
            Invoke-WebRequest -Uri 'https://awscli.amazonaws.com/AWSCLIV2.msi' -OutFile $msiPath
            $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$msiPath`"", '/qn', '/norestart') -Wait -PassThru
            Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
            Refresh-Path
            return ($proc.ExitCode -eq 0)
        }
        default {
            return $false
        }
    }
}

function Ensure-WinGetPackage([string]$ExeName, [string]$PackageId) {
    Refresh-Path
    if (Find-Exe $ExeName) {
        Write-Ok "$ExeName 이미 설치됨"
        return
    }

    $winget = Find-Exe 'winget.exe'
    $code   = -1
    if ($winget) {
        Write-Info "$PackageId 설치 중 (winget)..."
        $code = Run-Native $winget @(
            'install', '--id', $PackageId, '--exact', '--source', 'winget',
            '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
        ) -IgnoreExitCode
        Refresh-Path
    }

    if (-not (Find-Exe $ExeName)) {
        Write-Warn "$PackageId winget 설치 실패 (exit $code) - 공식 직접 다운로드로 자동 전환합니다."
        $fallbackOk = Install-DirectFallback $ExeName
        Refresh-Path
        if (-not $fallbackOk -or -not (Find-Exe $ExeName)) {
            throw "$ExeName 설치에 실패했거나 PATH에 반영되지 않았습니다 (winget exit $code). PowerShell을 닫고 새로 열어 다시 실행해 주세요."
        }
        Write-Ok "$ExeName 직접 다운로드 설치 완료 ($(Find-Exe $ExeName))"
        return
    }
    Write-Ok "$ExeName 설치 완료"
}

function Prompt-Text([string]$Label, [string]$Default = '', [switch]$Required) {
    while ($true) {
        $suffix = if ($Default) { " [기본값: $Default]" } else { '' }
        $val = (Read-Host "$Label$suffix").Trim()
        if (-not $val -and $Default) { $val = $Default }
        if ($Required -and -not $val) {
            Write-Warn "필수 입력값입니다. 다시 입력해 주세요."
            continue
        }
        return $val
    }
}

function Prompt-Secret([string]$Label, [int]$MinLength = 1) {
    while ($true) {
        $sec = Read-Host $Label -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        if ($plain.Length -lt $MinLength) {
            Write-Warn "최소 ${MinLength}자 이상 입력해야 합니다."
            continue
        }
        if ($plain -match '[\r\n"]') {
            Write-Warn '줄바꿈이나 큰따옴표(")는 사용할 수 없습니다.'
            continue
        }
        return $plain
    }
}

function Prompt-YesNo([string]$Question, [bool]$DefaultYes = $true) {
    $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    $ans = (Read-Host "$Question $hint").Trim().ToLower()
    if (-not $ans) { return $DefaultYes }
    return ($ans -eq 'y' -or $ans -eq 'yes')
}

function To-HclPath([string]$Path) {
    return ($Path.Trim().Trim('"') -replace '\\', '/')
}

function New-RandomAsciiPassword([int]$Length = 20) {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] $Length
    $rng   = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) {
        [void]$sb.Append($chars[$b % $chars.Length])
    }
    return $sb.ToString()
}

function Find-VmwareVmrun {
    $candidates = New-Object 'System.Collections.Generic.List[string]'

    foreach ($regPath in @(
        'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation',
        'HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation'
    )) {
        try {
            $installPath = (Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop).InstallPath
            if ($installPath) {
                $candidates.Add((Join-Path $installPath 'vmrun.exe'))
            }
        } catch {}
    }

    $candidates.Add('C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe')
    $candidates.Add('C:\Program Files\VMware\VMware Workstation\vmrun.exe')

    foreach ($drv in ([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady })) {
        $candidates.Add((Join-Path $drv.RootDirectory.FullName 'VMware\vmrun.exe'))
        $candidates.Add((Join-Path $drv.RootDirectory.FullName 'VMware\VMware Workstation\vmrun.exe'))
    }

    $fromPath = Find-Exe 'vmrun.exe'
    if ($fromPath) { $candidates.Add($fromPath) }

    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            return [IO.Path]::GetFullPath($p)
        }
    }
    return $null
}

function Scan-VmxDepth([string]$Dir, [int]$MaxDepth, [System.Collections.Generic.HashSet[string]]$Seen, [System.Collections.Generic.List[string]]$Found) {
    if ($MaxDepth -lt 0) { return }
    try {
        foreach ($file in [IO.Directory]::EnumerateFiles($Dir, '*.vmx')) {
            $full = [IO.Path]::GetFullPath($file)
            if ($Seen.Add($full.ToLowerInvariant())) { $Found.Add($full) }
        }
    } catch {}
    if ($MaxDepth -eq 0) { return }

    $skipDirs = @(
        'windows', 'program files', 'program files (x86)', 'programdata',
        '$recycle.bin', 'system volume information', 'recovery', 'perflogs',
        'msocache', 'intel', 'amd', 'nvidia', 'users', 'node_modules', '.git'
    )
    try {
        foreach ($sub in [IO.Directory]::EnumerateDirectories($Dir)) {
            $leaf = (Split-Path -Leaf $sub).ToLowerInvariant()
            if ($skipDirs -contains $leaf -or $leaf -like 'actions-runner*') { continue }
            Scan-VmxDepth -Dir $sub -MaxDepth ($MaxDepth - 1) -Seen $Seen -Found $Found
        }
    } catch {}
}

function Find-TemplateVmxCandidates {
    $seen  = New-Object 'System.Collections.Generic.HashSet[string]'
    $found = New-Object 'System.Collections.Generic.List[string]'

    $addPath = {
        param([string]$p)
        if ([string]::IsNullOrWhiteSpace($p)) { return }
        $clean = $p.Trim().Trim('"')
        if ($clean -notlike '*.vmx') { return }
        if (Test-Path -LiteralPath $clean -PathType Leaf) {
            $full = [IO.Path]::GetFullPath($clean)
            if ($seen.Add($full.ToLowerInvariant())) { $found.Add($full) }
        }
    }

    # [1] VMware Workstation inventory.vmls & preferences.ini
    $vmAppData = Join-Path $env:APPDATA 'VMware'
    $invFile   = Join-Path $vmAppData 'inventory.vmls'
    if (Test-Path -LiteralPath $invFile) {
        foreach ($line in (Get-Content -LiteralPath $invFile -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*vmlist\d+\.config\s*=\s*"([^"]+)"') { & $addPath $Matches[1] }
        }
    }
    $prefFile = Join-Path $vmAppData 'preferences.ini'
    if (Test-Path -LiteralPath $prefFile) {
        foreach ($line in (Get-Content -LiteralPath $prefFile -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*pref\.mruVM\d+\.filename\s*=\s*"([^"]+)"') { & $addPath $Matches[1] }
            if ($line -match '^\s*prefvmx\.defaultVMLocation\s*=\s*"([^"]+)"') {
                if (Test-Path -LiteralPath $Matches[1] -PathType Container) {
                    Scan-VmxDepth -Dir $Matches[1] -MaxDepth 2 -Seen $seen -Found $found
                }
            }
        }
    }

    # [2] 기본 사용자 VM 디렉토리
    foreach ($userVmDir in @(
        (Join-Path $env:USERPROFILE 'Documents\Virtual Machines'),
        (Join-Path $env:USERPROFILE 'Virtual Machines')
    )) {
        if (Test-Path -LiteralPath $userVmDir -PathType Container) {
            Scan-VmxDepth -Dir $userVmDir -MaxDepth 3 -Seen $seen -Found $found
        }
    }

    # [3] 모든 로컬 고정 드라이브(C:, D:, G: 등) 최대 3단계 깊이 스캔
    foreach ($drv in ([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady })) {
        Scan-VmxDepth -Dir $drv.RootDirectory.FullName -MaxDepth 3 -Seen $seen -Found $found
    }

    # 복제 대상(Hotel-Grafana, Hotel-DR-DB)은 원본 후보에서 제외
    $filtered = @($found | Where-Object { $_ -notmatch '(?i)(Hotel-Grafana|Hotel-DR-DB)' })

    # rocky / template / test 키워드 우선 정렬
    $ranked = $filtered | Sort-Object -Property @(
        @{ Expression = {
            if ($_ -match '(?i)rocky') { 0 }
            elseif ($_ -match '(?i)(template|base)') { 1 }
            elseif ($_ -match '(?i)test') { 2 }
            else { 3 }
        }},
        @{ Expression = { $_.Length } }
    )
    return @($ranked)
}

# ==============================================================================
# 0. 관리자 권한 확인
# ==============================================================================
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "PowerShell을 '관리자 권한으로 실행'한 뒤 다시 실행해 주세요."
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Magenta
Write-Host " Hotel EKS + Hybrid DR 원클릭 온보딩 ($RepoOwner/$RepoName)" -ForegroundColor Magenta
Write-Host "============================================================" -ForegroundColor Magenta

# ==============================================================================
# 1단계: 필수 도구 설치 (Git, Terraform, AWS CLI, kubectl, OpenSSH)
# ==============================================================================
Write-Step "1/7. 필수 도구 설치 확인"
Refresh-Path
Ensure-WinGetPackage 'git.exe'       'Git.Git'
Ensure-WinGetPackage 'terraform.exe' 'Hashicorp.Terraform'
Ensure-WinGetPackage 'aws.exe'       'Amazon.AWSCLI'
Ensure-WinGetPackage 'kubectl.exe'   'Kubernetes.kubectl'

$sshMissing = @('ssh.exe', 'scp.exe', 'ssh-keygen.exe') | Where-Object { -not (Find-Exe $_) }
if ($sshMissing) {
    Write-Info "Windows OpenSSH Client 설치 중..."
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0'
    if ($cap.State -ne 'Installed') {
        $res = Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0'
        if ($res.RestartNeeded) {
            throw "OpenSSH 설치 후 Windows 재부팅이 필요합니다. 재부팅 후 스크립트를 다시 실행해 주세요."
        }
    }
    Refresh-Path
}
foreach ($bin in @('ssh.exe', 'scp.exe', 'ssh-keygen.exe')) {
    if (-not (Find-Exe $bin)) { throw "$bin 을 찾을 수 없습니다. PowerShell을 다시 열어 실행하세요." }
}
Write-Ok "OpenSSH Client 준비 완료"

# ==============================================================================
# 2단계: 저장소 클론 + C:\hotel-config + SSH 키 준비
# ==============================================================================
Write-Step "2/7. 저장소 클론 및 기본 폴더/SSH 키 준비"

New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
Write-Ok "설정 폴더 준비: $ConfigDir"

if (Test-Path (Join-Path $RepoDir '.git')) {
    Write-Info "기존 저장소 발견($RepoDir) - 최신 main 브랜치 동기화 중..."
    Push-Location $RepoDir
    try {
        Run-Native 'git.exe' @('fetch', 'origin') | Out-Null
        Run-Native 'git.exe' @('checkout', 'main') | Out-Null
        Run-Native 'git.exe' @('pull', '--ff-only', 'origin', 'main') | Out-Null
    } finally {
        Pop-Location
    }
    Write-Ok "저장소 최신화 완료: $RepoDir"
} elseif (Test-Path $RepoDir) {
    throw "$RepoDir 폴더가 이미 존재하지만 Git 저장소가 아닙니다. 폴더를 비우거나 -RepoDir 옵션으로 다른 경로를 지정하세요."
} else {
    Write-Info "$RepoUrl.git 클론 중..."
    Run-Native 'git.exe' @('clone', "$RepoUrl.git", $RepoDir) | Out-Null
    Write-Ok "저장소 클론 완료: $RepoDir"
}

$sshKeyPath = Join-Path $env:USERPROFILE '.ssh\id_ed25519'
if (-not (Test-Path -LiteralPath $sshKeyPath)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $sshKeyPath) -Force | Out-Null
    $keygen = Find-Exe 'ssh-keygen.exe'
    $proc = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -f "' + $sshKeyPath + '"') -Wait -PassThru -NoNewWindow
    if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $sshKeyPath)) {
        throw "SSH 키 생성에 실패했습니다."
    }
    Write-Ok "새 SSH 키 생성 완료: $sshKeyPath"
} else {
    Write-Ok "기존 SSH 키 확인: $sshKeyPath"
}

# ==============================================================================
# 3단계: AWS 자격 증명 확인 및 로그인
# ==============================================================================
Write-Step "3/7. AWS 자격 증명 확인"

foreach ($v in @('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_SESSION_TOKEN', 'AWS_PROFILE')) {
    Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}
$env:AWS_PAGER = ''

$needAwsConfigure = $true
$checkAws = Run-NativeCapture 'aws.exe' @('sts', 'get-caller-identity', '--output', 'json')
if ($checkAws.ExitCode -eq 0) {
    $curId = $checkAws.Output | ConvertFrom-Json
    Write-Info "현재 설정된 AWS 계정: $($curId.Account) ($($curId.Arn))"
    if (Prompt-YesNo "이 AWS 계정을 그대로 사용할까요?" $true) {
        $needAwsConfigure = $false
    }
}

if ($needAwsConfigure) {
    Write-Info "본인 AWS 계정의 IAM Access Key / Secret Key를 입력합니다. (리전: $AwsRegion)"
    $ak = Prompt-Text "AWS Access Key ID" -Required
    $sk = Prompt-Secret "AWS Secret Access Key" -MinLength 16
    Run-Native 'aws.exe' @('configure', 'set', 'aws_access_key_id', $ak) | Out-Null
    Run-Native 'aws.exe' @('configure', 'set', 'aws_secret_access_key', $sk) | Out-Null
    Run-Native 'aws.exe' @('configure', 'set', 'region', $AwsRegion) | Out-Null
    Run-Native 'aws.exe' @('configure', 'set', 'output', 'json') | Out-Null
}

$idRes = Run-NativeCapture 'aws.exe' @('sts', 'get-caller-identity', '--output', 'json')
if ($idRes.ExitCode -ne 0) {
    throw "AWS 인증 확인 실패: $($idRes.Output)"
}
$caller    = $idRes.Output | ConvertFrom-Json
$accountId = $caller.Account
if ($accountId -notmatch '^\d{12}$') { throw "올바른 12자리 AWS Account ID를 가져오지 못했습니다." }
Write-Ok "AWS 인증 완료 - Account: $accountId ($($caller.Arn))"

# ==============================================================================
# 4단계: C:\hotel-config\terraform.tfvars 생성
# ==============================================================================
Write-Step "4/7. terraform.tfvars 설정"

$tfvarsPath = Join-Path $ConfigDir 'terraform.tfvars'
$writeTfvars = $true
if (Test-Path -LiteralPath $tfvarsPath) {
    Write-Info "기존 파일이 이미 존재합니다: $tfvarsPath"
    if (Prompt-YesNo "기존 terraform.tfvars를 그대로 유지할까요?" $true) {
        $writeTfvars = $false
        Write-Ok "기존 terraform.tfvars 유지"
    }
}

if ($writeTfvars) {
    $projectName = Prompt-Text "프로젝트 접두사 (project_name)" 'Hotel' -Required
    $domainName  = Prompt-Text "본인 도메인 (예: iamtaewon.shop)" -Required
    $alertEmail  = Prompt-Text "알람 수신 이메일 (alert_email, 생략 시 Enter)" ''

    # us-east-1 CloudFront ACM 인증서 ARN 자동 조회
    $detectedAcm = ''
    Write-Info "us-east-1 리전에서 '$domainName' ACM 인증서 자동 조회 중..."
    $acmRes = Run-NativeCapture 'aws.exe' @(
        'acm', 'list-certificates', '--region', 'us-east-1',
        '--certificate-statuses', 'ISSUED', '--output', 'json'
    )
    if ($acmRes.ExitCode -eq 0) {
        $certs = ($acmRes.Output | ConvertFrom-Json).CertificateSummaryList
        $match = $certs | Where-Object {
            $_.DomainName -eq $domainName -or $_.DomainName -eq "*.$domainName"
        } | Select-Object -First 1
        if ($match) {
            $detectedAcm = $match.CertificateArn
            Write-Ok "us-east-1 ACM 인증서 자동 탐지됨: $detectedAcm"
        } else {
            Write-Warn "us-east-1에서 '$domainName' 발급 완료 인증서를 찾지 못했습니다. 직접 입력해 주세요."
        }
    }
    $acmArn = Prompt-Text "CloudFront용 us-east-1 ACM 인증서 ARN" $detectedAcm -Required

    $dockerImage = Prompt-Text "웹 Docker 이미지 (docker_image)" 'iamtaewon/hotel-web:v2' -Required
    $dbUser      = Prompt-Text "RDS 관리자 아이디 (db_username)" 'admin' -Required
    $dbPass      = Prompt-Secret "RDS 관리자 비밀번호 (8자 이상, 따옴표 제외)" -MinLength 8
    $secretKey   = Prompt-Secret "웹 앱 세션 암호화 키 (secret_key, 8자 이상)" -MinLength 8

    Write-Host ""
    Write-Info "VMware vmrun.exe 및 원본 Rocky 10 .vmx 경로를 자동 탐색 중입니다..."

    # [1] vmrun.exe 자동 탐지
    $vmrunPath = Find-VmwareVmrun
    if ($vmrunPath) {
        Write-Ok "vmrun.exe 자동 탐지됨: $vmrunPath"
    } else {
        Write-Warn "vmrun.exe를 자동으로 찾지 못했습니다. 직접 입력해 주세요."
        $vmrunPath = (Prompt-Text "VMware vmrun.exe 경로" 'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe' -Required).Trim().Trim('"')
        while (-not (Test-Path -LiteralPath $vmrunPath -PathType Leaf)) {
            Write-Warn "해당 경로에 vmrun.exe가 없습니다: $vmrunPath"
            $vmrunPath = (Prompt-Text "VMware vmrun.exe 경로를 다시 입력하세요" -Required).Trim().Trim('"')
        }
    }

    # [2] 원본 Rocky 10 템플릿 .vmx 자동 탐지 (inventory.vmls + 기본 폴더 + 로컬 드라이브 스캔)
    $vmxCandidates = Find-TemplateVmxCandidates
    $templateVmx   = ''
    if ($vmxCandidates.Count -eq 1) {
        Write-Ok "원본 템플릿 .vmx 자동 탐지됨: $($vmxCandidates[0])"
        if (Prompt-YesNo "이 .vmx를 원본 템플릿으로 사용할까요?" $true) {
            $templateVmx = $vmxCandidates[0]
        }
    } elseif ($vmxCandidates.Count -gt 1) {
        Write-Ok "VMware .vmx 후보 $($vmxCandidates.Count)개를 찾았습니다:"
        for ($idx = 0; $idx -lt $vmxCandidates.Count; $idx++) {
            $tag = if ($idx -eq 0) { ' (권장)' } else { '' }
            Write-Host ("  [{0}] {1}{2}" -f ($idx + 1), $vmxCandidates[$idx], $tag) -ForegroundColor White
        }
        while (-not $templateVmx) {
            $pick = (Prompt-Text "사용할 번호 선택 또는 .vmx 경로 직접 입력" '1' -Required).Trim().Trim('"')
            if ($pick -match '^\d+$') {
                $num = [int]$pick
                if ($num -ge 1 -and $num -le $vmxCandidates.Count) {
                    $templateVmx = $vmxCandidates[$num - 1]
                } else {
                    Write-Warn "1~$($vmxCandidates.Count) 사이의 번호를 입력해 주세요."
                }
            } elseif (Test-Path -LiteralPath $pick -PathType Leaf) {
                $templateVmx = [IO.Path]::GetFullPath($pick)
            } else {
                Write-Warn "유효한 번호나 .vmx 파일 경로가 아닙니다: $pick"
            }
        }
    } else {
        Write-Warn "PC에서 원본 .vmx 파일을 자동으로 찾지 못했습니다. 직접 입력해 주세요."
    }

    while (-not $templateVmx -or -not (Test-Path -LiteralPath $templateVmx -PathType Leaf)) {
        $templateVmx = (Prompt-Text "원본 Rocky 10 템플릿 .vmx 절대 경로 (예: C:\VM\Rocky10\Rocky10.vmx)" -Required).Trim().Trim('"')
        if (-not (Test-Path -LiteralPath $templateVmx -PathType Leaf)) {
            Write-Warn "해당 경로에 .vmx 파일이 없습니다: $templateVmx"
            $templateVmx = ''
        }
    }
    $templateVmx = [IO.Path]::GetFullPath($templateVmx)

    # 원본 템플릿 VM 전원 ON 여부 확인 경고
    $runningCheck = Run-NativeCapture $vmrunPath @('-T', 'ws', 'list')
    if ($runningCheck.ExitCode -eq 0 -and ($runningCheck.Output -split "`r?`n") -contains $templateVmx) {
        Write-Warn "주의: 선택한 원본 템플릿 VM이 현재 켜져 있습니다! apply 실행 전에 반드시 전원을 꺼(Power Off) 주세요."
    }

    # [3] Hotel-Grafana / Hotel-DR-DB 경로 자동 산출 (원본 상위 폴더 기준)
    $vmBaseDir   = Split-Path -Parent (Split-Path -Parent $templateVmx)
    if (-not $vmBaseDir) { $vmBaseDir = Split-Path -Parent $templateVmx }
    $grafanaVmx  = Join-Path $vmBaseDir 'Hotel-Grafana\Hotel-Grafana.vmx'
    $drVmx       = Join-Path $vmBaseDir 'Hotel-DR-DB\Hotel-DR-DB.vmx'

    Write-Ok "복제 대상 경로 자동 설정됨:"
    Write-Host "  - Hotel-Grafana : $grafanaVmx" -ForegroundColor Gray
    Write-Host "  - Hotel-DR-DB   : $drVmx" -ForegroundColor Gray
    if (-not (Prompt-YesNo "위 복제 대상 경로를 그대로 사용할까요?" $true)) {
        $grafanaVmx = (Prompt-Text "생성될 Hotel-Grafana .vmx 경로" $grafanaVmx -Required).Trim().Trim('"')
        $drVmx      = (Prompt-Text "생성될 Hotel-DR-DB .vmx 경로" $drVmx -Required).Trim().Trim('"')
    }
    $vmwareSshUser  = Prompt-Text "VMware SSH 접속 계정 (원본 VM에 별도 계정이 없으면 root 권장)" 'root' -Required
    $rockyRootPw    = Prompt-Secret "원본 Rocky 10 VM의 root 비밀번호" -MinLength 1
    $grafanaAdminPw = Prompt-Secret "Grafana 관리자 비밀번호 (12자 이상 필수)" -MinLength 12
    $drReplPw       = New-RandomAsciiPassword 20
    Write-Ok "DR DB 복제 계정(hotel_dr_repl) 비밀번호 20자리 자동 생성 완료"

    $alertLine = if ($alertEmail) { "alert_email                = `"$alertEmail`"" } else { '# alert_email              = null' }

    $tfvarsContent = @"
# Auto-generated by onboard.ps1 (DO NOT COMMIT THIS FILE)
aws_region                 = "$AwsRegion"
project_name               = "$projectName"
domain_name                = "$domainName"
acm_cert_arn_us_east_1     = "$acmArn"
$alertLine

# Application & RDS
docker_image               = "$dockerImage"
db_name                    = "hotel_db"
db_username                = "$dbUser"
db_password                = "$dbPass"
secret_key                 = "$secretKey"
desired_capacity           = 2

# VMware Workstation (Grafana + Hybrid DR DB)
vmware_vmrun               = "$(To-HclPath $vmrunPath)"
vmware_template_vmx        = "$(To-HclPath $templateVmx)"
vmware_target_vmx          = "$(To-HclPath $grafanaVmx)"
vmware_dr_target_vmx       = "$(To-HclPath $drVmx)"
vmware_ssh_user            = "$vmwareSshUser"
vmware_ssh_private_key     = "$(To-HclPath $sshKeyPath)"
vmware_guest_root_password = "$rockyRootPw"
grafana_admin_password     = "$grafanaAdminPw"
enable_dr                  = true
dr_replication_password    = "$drReplPw"
retain_monitoring_logs     = false
"@

    [IO.File]::WriteAllText($tfvarsPath, ($tfvarsContent -replace "`r`n", "`n"), $utf8NoBom)
    Write-Ok "terraform.tfvars 생성 완료: $tfvarsPath"
} else {
    # 기존 terraform.tfvars 유지 시 dr_replication_password 누락 여부 자동 보완
    $existingRaw = Get-Content -LiteralPath $tfvarsPath -Raw -Encoding UTF8
    if ($existingRaw -notmatch '(?m)^\s*enable_dr\s*=\s*false' -and $existingRaw -notmatch '(?m)^\s*dr_replication_password\s*=\s*"[^"]{8,32}"') {
        $drReplPw = New-RandomAsciiPassword 20
        $updated  = $existingRaw.TrimEnd() + "`ndr_replication_password    = `"$drReplPw`"`n"
        [IO.File]::WriteAllText($tfvarsPath, ($updated -replace "`r`n", "`n"), $utf8NoBom)
        Write-Ok "기존 terraform.tfvars에 누락된 dr_replication_password를 자동 추가했습니다."
    }
}

# ==============================================================================
# 5단계: GitHub OIDC Provider + IAM Role + aws-config.json 생성
# ==============================================================================
Write-Step "5/7. GitHub OIDC Role 및 aws-config.json 구성"

$oidcArn = "arn:aws:iam::${accountId}:oidc-provider/token.actions.githubusercontent.com"
$oidcCheck = Run-NativeCapture 'aws.exe' @('iam', 'get-open-id-connect-provider', '--open-id-connect-provider-arn', $oidcArn)
if ($oidcCheck.ExitCode -ne 0) {
    Write-Info "GitHub OIDC Provider 생성 중..."
    Run-Native 'aws.exe' @(
        'iam', 'create-open-id-connect-provider',
        '--url', 'https://token.actions.githubusercontent.com',
        '--client-id-list', 'sts.amazonaws.com',
        '--thumbprint-list', '6938fd4d98bab03faadb97b34396831e3780aea1', '1c58a3a8518e8759bf075b76b750d4f2df264fcd'
    ) | Out-Null
    Write-Ok "GitHub OIDC Provider 생성 완료"
} else {
    Write-Ok "기존 GitHub OIDC Provider 확인 완료"
}

# GitHub 소유자 숫자 ID 조회 (신규 Immutable sub claim 자동 대응)
$ownerId = '*'
try {
    $ghUser = Invoke-RestMethod -Uri "https://api.github.com/users/$RepoOwner" -Headers @{ 'User-Agent' = 'hotel-onboard-ps1' } -TimeoutSec 10
    if ($ghUser.id) { $ownerId = [string]$ghUser.id }
} catch {
    Write-Warn "GitHub API에서 소유자 ID를 조회하지 못해 와일드카드(@*) 패턴을 사용합니다."
}

$requiredSubs = @(
    "repo:${RepoOwner}@${ownerId}/${RepoName}@*:*",
    "repo:${RepoOwner}/${RepoName}:*"
)

$roleCheck = Run-NativeCapture 'aws.exe' @('iam', 'get-role', '--role-name', $RoleName, '--output', 'json')
$tmpTrust  = Join-Path $env:TEMP ("oidc-trust-" + [guid]::NewGuid().ToString('N') + ".json")

try {
    if ($roleCheck.ExitCode -ne 0) {
        Write-Info "IAM Role '$RoleName' 신규 생성 중..."
        $trustObj = @{
            Version   = '2012-10-17'
            Statement = @(
                @{
                    Effect    = 'Allow'
                    Principal = @{ Federated = $oidcArn }
                    Action    = 'sts:AssumeRoleWithWebIdentity'
                    Condition = @{
                        StringEquals = @{ 'token.actions.githubusercontent.com:aud' = 'sts.amazonaws.com' }
                        StringLike   = @{ 'token.actions.githubusercontent.com:sub' = $requiredSubs }
                    }
                }
            )
        }
        [IO.File]::WriteAllText($tmpTrust, ($trustObj | ConvertTo-Json -Depth 10), $utf8NoBom)
        Run-Native 'aws.exe' @(
            'iam', 'create-role',
            '--role-name', $RoleName,
            '--max-session-duration', '3600',
            '--assume-role-policy-document', "file://$tmpTrust"
        ) | Out-Null
        Run-Native 'aws.exe' @(
            'iam', 'attach-role-policy',
            '--role-name', $RoleName,
            '--policy-arn', 'arn:aws:iam::aws:policy/AdministratorAccess'
        ) | Out-Null
        Write-Ok "IAM Role 생성 및 권한 연결 완료: $RoleName"
    } else {
        Write-Info "기존 IAM Role '$RoleName' 발견 - 기존 신뢰 정책을 보존하면서 $RepoName 패턴 병합 중..."
        $roleJson = ($roleCheck.Output | ConvertFrom-Json).Role
        $doc = $roleJson.AssumeRolePolicyDocument
        if ($doc -is [string]) {
            $doc = [System.Uri]::UnescapeDataString($doc) | ConvertFrom-Json
        }

        $existingSubs = New-Object 'System.Collections.Generic.List[string]'
        foreach ($st in @($doc.Statement)) {
            if ($st.Condition -and $st.Condition.StringLike -and $st.Condition.StringLike.'token.actions.githubusercontent.com:sub') {
                foreach ($item in @($st.Condition.StringLike.'token.actions.githubusercontent.com:sub')) {
                    if (-not $existingSubs.Contains([string]$item)) { $existingSubs.Add([string]$item) }
                }
            }
        }
        foreach ($sub in $requiredSubs) {
            if (-not $existingSubs.Contains($sub)) { $existingSubs.Add($sub) }
        }

        $mergedTrust = @{
            Version   = '2012-10-17'
            Statement = @(
                @{
                    Effect    = 'Allow'
                    Principal = @{ Federated = $oidcArn }
                    Action    = 'sts:AssumeRoleWithWebIdentity'
                    Condition = @{
                        StringEquals = @{ 'token.actions.githubusercontent.com:aud' = 'sts.amazonaws.com' }
                        StringLike   = @{ 'token.actions.githubusercontent.com:sub' = @($existingSubs) }
                    }
                }
            )
        }
        [IO.File]::WriteAllText($tmpTrust, ($mergedTrust | ConvertTo-Json -Depth 10), $utf8NoBom)
        Run-Native 'aws.exe' @(
            'iam', 'update-assume-role-policy',
            '--role-name', $RoleName,
            '--policy-document', "file://$tmpTrust"
        ) | Out-Null
        Write-Ok "IAM Role 신뢰 정책 병합 완료 ($($existingSubs.Count)개 패턴 유지)"
    }
} finally {
    Remove-Item -LiteralPath $tmpTrust -Force -ErrorAction SilentlyContinue
}

$roleArn = "arn:aws:iam::${accountId}:role/${RoleName}"
$awsConfigPath = Join-Path $ConfigDir 'aws-config.json'
$awsConfigObj  = [ordered]@{
    account_id = $accountId
    region     = $AwsRegion
    role_arn   = $roleArn
}
[IO.File]::WriteAllText($awsConfigPath, ($awsConfigObj | ConvertTo-Json -Depth 4), $utf8NoBom)
Write-Ok "aws-config.json 저장 완료: $awsConfigPath"

# ==============================================================================
# 6단계: S3 원격 백엔드 및 backend.hcl 구성
# ==============================================================================
Write-Step "6/7. Terraform S3 백엔드 및 backend.hcl 구성"

$setupBackendScript = Join-Path $RepoDir 'terraform\scripts\setup-backend.ps1'
if (Test-Path -LiteralPath $setupBackendScript) {
    Write-Info "저장소의 setup-backend.ps1 실행 중..."
    & $setupBackendScript -ConfigDir $ConfigDir
    Write-Ok "S3 백엔드 및 backend.hcl 구성 완료"
} else {
    $bucket = "hotel-terraform-state-$accountId"
    $head = Run-NativeCapture 'aws.exe' @('s3api', 'head-bucket', '--bucket', $bucket, '--expected-bucket-owner', $accountId)
    if ($head.ExitCode -ne 0) {
        Write-Info "S3 상태 버킷 생성 중: $bucket"
        Run-Native 'aws.exe' @(
            's3api', 'create-bucket',
            '--bucket', $bucket,
            '--region', $AwsRegion,
            '--create-bucket-configuration', "LocationConstraint=$AwsRegion"
        ) | Out-Null
    }
    Run-Native 'aws.exe' @('s3api', 'put-public-access-block', '--bucket', $bucket,
        '--public-access-block-configuration', 'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true') | Out-Null
    Run-Native 'aws.exe' @('s3api', 'put-bucket-versioning', '--bucket', $bucket,
        '--versioning-configuration', 'Status=Enabled') | Out-Null

    $backendHcl = @"
bucket       = "$bucket"
key          = "hotel/terraform.tfstate"
region       = "$AwsRegion"
encrypt      = true
use_lockfile = true
"@
    $backendPath = Join-Path $ConfigDir 'backend.hcl'
    [IO.File]::WriteAllText($backendPath, ($backendHcl -replace "`r`n", "`n"), $utf8NoBom)
    Write-Ok "S3 백엔드($bucket) 및 backend.hcl 생성 완료"
}

# ==============================================================================
# 7단계: GitHub Self-Hosted Runner 설치·등록 및 실행
# ==============================================================================
Write-Step "7/7. GitHub Self-Hosted Runner 설정 ($RepoName)"

New-Item -ItemType Directory -Path $RunnerDir -Force | Out-Null
Push-Location $RunnerDir
try {
    if (-not (Test-Path -LiteralPath (Join-Path $RunnerDir 'config.cmd'))) {
        Write-Info "최신 GitHub Actions Windows Runner 다운로드 중..."
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/actions/runner/releases/latest' -Headers @{ 'User-Agent' = 'hotel-onboard-ps1' }
        $asset   = $release.assets | Where-Object { $_.name -like 'actions-runner-win-x64-*.zip' } | Select-Object -First 1
        if (-not $asset) { throw "최신 Windows Runner 패키지를 찾지 못했습니다." }
        $zipPath = Join-Path $RunnerDir $asset.name
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipPath
        Write-Info "압축 해제 중..."
        Expand-Archive -Path $zipPath -DestinationPath $RunnerDir -Force
        Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
        Write-Ok "Runner 다운로드 및 압축 해제 완료: $RunnerDir"
    } else {
        Write-Ok "기존 Runner 바이너리 확인됨: $RunnerDir"
    }

    $needRegister = $true
    if (Test-Path -LiteralPath (Join-Path $RunnerDir '.runner')) {
        Write-Info "이미 등록된 Runner 설정(.runner)이 있습니다."
        if (-not (Prompt-YesNo "Runner를 새로 등록(덮어쓰기)할까요?" $false)) {
            $needRegister = $false
            Write-Ok "기존 Runner 등록 유지"
        }
    }

    if ($needRegister) {
        $validUsers = @('taewon', 'jiwon', 'hojun', 'daeseung', 'sejung', 'bomin')
        $deployUser = Prompt-Text "GitHub Actions 배포 사용자 선택 ($($validUsers -join ' / '))" 'taewon' -Required
        while ($validUsers -notcontains $deployUser) {
            Write-Warn "허용된 사용자 중에서 입력해 주세요: $($validUsers -join ', ')"
            $deployUser = Prompt-Text "GitHub Actions 배포 사용자 선택" 'taewon' -Required
        }
        $runnerLabel = "hotel-$deployUser"
        $runnerName  = "$($env:COMPUTERNAME)-$RepoName-$deployUser"

        Write-Host ""
        Write-Host "브라우저에서 아래 페이지로 이동해 'Windows' 선택 후 --token 뒤의 등록 토큰을 복사하세요:" -ForegroundColor Yellow
        Write-Host "  $RepoUrl/settings/actions/runners/new" -ForegroundColor White
        Write-Host ""
        $runnerToken = Prompt-Text "GitHub Runner 등록 토큰 (--token 값)" -Required

        Write-Info "Runner 등록 중 (라벨: $runnerLabel / 서비스 등록 안 함)..."
        Run-Native (Join-Path $RunnerDir 'config.cmd') @(
            '--url', $RepoUrl,
            '--token', $runnerToken,
            '--name', $runnerName,
            '--labels', $runnerLabel,
            '--work', '_work',
            '--unattended',
            '--replace'
        ) | Out-Null
        Write-Ok "Runner 등록 완료! (라벨: $runnerLabel)"
    }

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host " 모든 온보딩 설정이 완료되었습니다!" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Green
    Write-Host " - 설정 폴더   : $ConfigDir"
    Write-Host " - 저장소 경로 : $RepoDir"
    Write-Host " - 러너 경로   : $RunnerDir"
    Write-Host " - 다음 단계   : 원본 Rocky 10 VM 전원 OFF 확인 -> GitHub Actions에서 plan -> apply 실행"
    Write-Host ""

    if (-not $SkipRunnerStart -and (Prompt-YesNo "지금 바로 Runner(.\run.cmd)를 실행해 대기 상태로 전환할까요?" $true)) {
        Write-Info "Runner 실행 중... (중지하려면 Ctrl+C)"
        & (Join-Path $RunnerDir 'run.cmd')
    } else {
        Write-Info "나중에 실행하려면 다음 명령어를 입력하세요:"
        Write-Host "  cd `"$RunnerDir`"; .\run.cmd" -ForegroundColor Yellow
    }
} finally {
    Pop-Location
}
