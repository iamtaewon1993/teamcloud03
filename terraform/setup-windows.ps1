# Hotel Terraform - Windows prerequisites
# Supports manual execution and GitHub Actions (Grafana + Hybrid DR DB).

[CmdletBinding()]
param(
    [switch]$InstallGit,
    [switch]$ConfigureAws,
    [switch]$Automation,
    [string]$VarsFile = '',
    [ValidateSet('apply','destroy','plan')]
    [string]$DeployAction = 'apply'
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$warnings = New-Object 'System.Collections.Generic.List[string]'

if ($env:GITHUB_ACTIONS -eq 'true') {
    $Automation = $true
}

if (!$VarsFile) {
    if ($Automation) {
        $VarsFile = 'C:\hotel-config\terraform.tfvars'
    } else {
        $VarsFile = Join-Path $root 'terraform.tfvars'
    }
}

function Warn([string]$Message) {
    $warnings.Add($Message)
    Write-Warning $Message
}

function Check-Problem([string]$Message) {
    if ($Automation) {
        throw $Message
    }
    Warn $Message
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)

    return $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Refresh-Path {
    $paths = @(
        $env:Path
        [Environment]::GetEnvironmentVariable('Path','Machine')
        [Environment]::GetEnvironmentVariable('Path','User')
        "$env:ProgramFiles\Amazon\AWSCLIV2"
        "$env:ProgramFiles\Git\cmd"
        "$env:ProgramFiles\WinGet\Links"
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links"
        "$env:LOCALAPPDATA\Microsoft\WindowsApps"
        "$env:SystemRoot\System32\OpenSSH"
    )

    $env:Path = (
        ($paths -join ';') -split ';' |
        Where-Object { $_ } |
        Select-Object -Unique
    ) -join ';'
}

function Find-Exe([string]$Name) {
    $cmd = Get-Command $Name `
        -CommandType Application `
        -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($cmd) {
        return $cmd.Source
    }
}

function Run-Native(
    [string]$Exe,
    [string[]]$Arguments
) {
    $old = $ErrorActionPreference

    try {
        $ErrorActionPreference = 'Continue'
        & $Exe @Arguments
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }

    if ($code -ne 0) {
        throw "$Exe failed (exit $code)."
    }
}

function Add-UserPath([string]$Dir) {
    if (!(Test-Path -LiteralPath $Dir -PathType Container)) { return }
    $norm = $Dir.TrimEnd('\')
    $existing = (([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';') +
                 ([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')) | Where-Object { $_ }
    if ($existing | Where-Object { $_.TrimEnd('\') -ieq $norm }) { return }

    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $updated = if ($raw) { "$($raw.TrimEnd(';'));$norm" } else { $norm }
        $key.SetValue('Path', $updated, [Microsoft.Win32.RegistryValueKind]::ExpandString)

        if (-not ('Win32.NativeEnvBroadcast' -as [type])) {
            $sig = '[DllImport("user32.dll",SetLastError=true,CharSet=CharSet.Auto)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd,uint Msg,UIntPtr wParam,string lParam,uint fuFlags,uint uTimeout,out UIntPtr lpdwResult);'
            Add-Type -MemberDefinition $sig -Name 'NativeEnvBroadcast' -Namespace 'Win32' | Out-Null
        }
        $res = [UIntPtr]::Zero
        $null = [Win32.NativeEnvBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$res)
        Write-Host "[OK] Added $norm to permanent User PATH."
    } finally { $key.Close() }
}

function Ensure-Package(
    [string]$ExeName,
    [string]$PackageId,
    [string]$Scope = ''
) {
    Refresh-Path

    $exe = Find-Exe $ExeName
    if ($exe) {
        Add-UserPath (Split-Path -Parent $exe)
        Write-Host "[OK] $ExeName already installed."
        return
    }

    $winget = Find-Exe 'winget.exe'

    if (!$winget) {
        throw 'WinGet not found. Install Microsoft App Installer.'
    }

    $installArgs = @(
        'install'
        '--id', $PackageId
        '--exact'
        '--source', 'winget'
        '--accept-package-agreements'
        '--accept-source-agreements'
        '--disable-interactivity'
        '--silent'
    )

    if ($Scope) {
        $installArgs += @('--scope', $Scope)
    }

    Write-Host "[INSTALL] $PackageId"

    Run-Native $winget $installArgs

    Refresh-Path

    $exe = Find-Exe $ExeName
    if (!$exe) {
        throw "$ExeName unavailable. Restart PowerShell or Runner."
    }
    Add-UserPath (Split-Path -Parent $exe)
}

function To-TfPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    return ($Path.Trim() -replace '\\', '/')
}

function Test-Placeholder([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return $true }
    return ($Value -match '(?i)(YOUR_|CHANGE_ME|REPLACE_|<[^>]+>|^auto$)')
}

function Get-VarsFileEntry([string]$Name) {
    $result = @{ Found = $false; Value = '' }

    if (Test-Path -LiteralPath $VarsFile -PathType Leaf) {
        $pattern = '^\s*' +
            [regex]::Escape($Name) +
            '\s*=\s*"([^"\r\n]*)"\s*(?:#.*)?$'

        foreach ($line in Get-Content -LiteralPath $VarsFile -Encoding UTF8) {
            if ($line -match $pattern) {
                $result.Found = $true
                $result.Value = $Matches[1]
                break
            }
        }
    }

    return $result
}

function Read-PathSetting(
    [string]$Name,
    [string]$Default = ''
) {
    $value = [Environment]::GetEnvironmentVariable("TF_VAR_$Name")
    if (!$value) {
        $value = $Default
    }

    $entry = Get-VarsFileEntry $Name
    if ($entry.Found) {
        $value = $entry.Value
    }

    return $value
}

function Read-BoolSetting(
    [string]$Name,
    [bool]$Default = $true
) {
    $value = $Default
    $envVal = [Environment]::GetEnvironmentVariable("TF_VAR_$Name")
    if ($envVal -match '^(?i)(true|false)$') {
        $value = ($envVal -ieq 'true')
    }

    if (Test-Path -LiteralPath $VarsFile -PathType Leaf) {
        $pattern = '^\s*' + [regex]::Escape($Name) + '\s*=\s*(true|false)\s*(?:#.*)?$'
        foreach ($line in Get-Content -LiteralPath $VarsFile -Encoding UTF8) {
            if ($line -match $pattern) {
                $value = ($Matches[1] -ieq 'true')
                break
            }
        }
    }

    return $value
}

function Export-TfVar(
    [string]$Name,
    [string]$Value,
    [switch]$UpdateVarsFile,
    [switch]$NoPathNormalize
) {
    $tfValue = if ($NoPathNormalize) { $Value.Trim() } else { To-TfPath $Value }
    if (!$tfValue) { return }

    [Environment]::SetEnvironmentVariable("TF_VAR_$Name", $tfValue, 'Process')

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if ($Automation -and $env:GITHUB_ENV) {
        [IO.File]::AppendAllText(
            $env:GITHUB_ENV,
            "TF_VAR_$Name=$tfValue`n",
            $utf8NoBom
        )
    }

    if ($UpdateVarsFile -and (Test-Path -LiteralPath $VarsFile -PathType Leaf)) {
        $pattern = '^\s*' +
            [regex]::Escape($Name) +
            '\s*=\s*"([^"\r\n]*)"\s*(?:#.*)?$'

        $lines = @(Get-Content -LiteralPath $VarsFile -Encoding UTF8)
        $replaced = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match $pattern) {
                $lines[$i] = "$Name = `"$tfValue`""
                $replaced = $true
                break
            }
        }

        if ($replaced) {
            [IO.File]::WriteAllText(
                $VarsFile,
                ($lines -join "`r`n") + "`r`n",
                $utf8NoBom
            )
            Write-Host "[AUTO] Updated placeholder $Name in $VarsFile -> $tfValue"
            return
        }
    }

    Write-Host "[AUTO] $Name -> $tfValue"
}

function Find-Vmrun {
    $exe = Find-Exe 'vmrun.exe'
    if ($exe) { return $exe }

    $candidates = @(
        "${env:ProgramFiles(x86)}\VMware\VMware Workstation\vmrun.exe"
        "$env:ProgramFiles\VMware\VMware Workstation\vmrun.exe"
        "${env:ProgramFiles(x86)}\VMware\VMware VIX\vmrun.exe"
        "$env:ProgramFiles\VMware\VMware VIX\vmrun.exe"
        'D:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe'
        'D:\Program Files\VMware\VMware Workstation\vmrun.exe'
    )

    foreach ($regPath in @(
        'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation'
        'HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation'
    )) {
        try {
            $props = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
            if ($props -and $props.InstallPath) {
                $candidates += (Join-Path $props.InstallPath 'vmrun.exe')
            }
        } catch {}
    }

    foreach ($p in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            return $p
        }
    }

    return ''
}

function Find-SshPrivateKey {
    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    foreach ($file in @('id_ed25519', 'id_rsa', 'id_ecdsa')) {
        $candidate = Join-Path $sshDir $file
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    return (Join-Path $sshDir 'id_ed25519')
}

function Find-RockyTemplateVmx([string[]]$ExcludePaths = @()) {
    $rawCandidates = New-Object 'System.Collections.Generic.List[string]'
    $searchDirs = New-Object 'System.Collections.Generic.List[string]'

    # 1. VMware Workstation inventory
    $invFile = Join-Path $env:APPDATA 'VMware\inventory.vmls'
    if (Test-Path -LiteralPath $invFile -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $invFile -ErrorAction SilentlyContinue) {
            if ($line -match '^\s*vmlist\d+\.config\s*=\s*"([^"]+\.vmx)"\s*$') {
                $rawCandidates.Add($Matches[1])
            }
        }
    }

    # 2. VMware default VM directory from preferences.ini
    $prefFile = Join-Path $env:APPDATA 'VMware\preferences.ini'
    if (Test-Path -LiteralPath $prefFile -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $prefFile -ErrorAction SilentlyContinue) {
            if ($line -match '^\s*prefvmx\.defaultVMPath\s*=\s*"([^"]+)"\s*$') {
                $searchDirs.Add($Matches[1])
            }
        }
    }

    # 3. Common VM directories on system drive
    $myDocs = [Environment]::GetFolderPath('MyDocuments')
    foreach ($d in @(
        (Join-Path $env:USERPROFILE 'Documents\Virtual Machines')
        $(if ($myDocs) { Join-Path $myDocs 'Virtual Machines' })
        'C:\VMware'
        'C:\VMs'
        'C:\Virtual Machines'
    )) {
        if ($d) { $searchDirs.Add($d) }
    }

    foreach ($dir in ($searchDirs | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique)) {
        Get-ChildItem -LiteralPath $dir -Filter '*.vmx' -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |
            ForEach-Object { $rawCandidates.Add($_.FullName) }
    }

    # 4. All other fixed local volumes (D:, E:, G:, etc.) up to 3 levels deep
    $skipRootDirs = @('$RECYCLE.BIN', 'System Volume Information', 'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Recovery')
    $extraDrives = [System.IO.DriveInfo]::GetDrives() | Where-Object {
        $_.IsReady -and $_.DriveType -eq 'Fixed' -and ($_.Name -notlike "$env:SystemDrive*")
    }

    foreach ($drv in $extraDrives) {
        Get-ChildItem -LiteralPath $drv.RootDirectory.FullName -Filter '*.vmx' -File -ErrorAction SilentlyContinue |
            ForEach-Object { $rawCandidates.Add($_.FullName) }

        Get-ChildItem -LiteralPath $drv.RootDirectory.FullName -Directory -ErrorAction SilentlyContinue |
            Where-Object { $skipRootDirs -notcontains $_.Name } |
            ForEach-Object {
                Get-ChildItem -LiteralPath $_.FullName -Filter '*.vmx' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                    ForEach-Object { $rawCandidates.Add($_.FullName) }
            }
    }

    $excludeFulls = @()
    foreach ($ep in $ExcludePaths) {
        if ($ep -and [IO.Path]::IsPathRooted($ep)) {
            try { $excludeFulls += [IO.Path]::GetFullPath($ep).ToLowerInvariant() } catch {}
        }
    }

    $uniqueMap = @{}
    foreach ($c in $rawCandidates) {
        if (!$c -or !(Test-Path -LiteralPath $c -PathType Leaf)) { continue }
        try { $full = [IO.Path]::GetFullPath($c) } catch { continue }

        if ($excludeFulls -contains $full.ToLowerInvariant()) { continue }

        $parentName = Split-Path -Leaf (Split-Path -Parent $full)
        $fileName = Split-Path -Leaf $full
        $label = "$parentName/$fileName"

        if ($label -match '(?i)(hotel[-_ ]?grafana|grafana|hotel[-_ ]?dr[-_ ]?db|dr[-_ ]?db|clone)') { continue }

        $uniqueMap[$full.ToLowerInvariant()] = $full
    }

    $allValid = @($uniqueMap.Values)
    if ($allValid.Count -eq 0) { return '' }

    $ranked = $allValid | ForEach-Object {
        $item = Get-Item -LiteralPath $_
        $label = "$(Split-Path -Leaf $item.DirectoryName)/$($item.Name)"
        $hasRocky = $label -match '(?i)(test|rocky)'
        $hasTemplate = $label -match '(?i)(template|base|orig|master)'

        $priority = if ($hasRocky -and $hasTemplate) { 1 }
                    elseif ($hasRocky) { 2 }
                    elseif ($hasTemplate) { 3 }
                    else { 4 }

        [PSCustomObject]@{
            Path     = $_
            Priority = $priority
            Modified = $item.LastWriteTime
        }
    } | Sort-Object Priority, @{ Expression = 'Modified'; Descending = $true }

    $preferred = @($ranked | Where-Object { $_.Priority -le 3 })
    if ($preferred.Count -ge 1) {
        if ($preferred.Count -gt 1) {
            Write-Host "[INFO] Multiple VMX templates found. Selecting: $($preferred[0].Path)"
        }
        return $preferred[0].Path
    }

    if ($allValid.Count -eq 1) {
        return $allValid[0]
    }

    return ''
}

function Resolve-SiblingVmx([string]$TemplatePath, [string]$VmName) {
    if ($TemplatePath -and [IO.Path]::IsPathRooted($TemplatePath)) {
        $templateDir = Split-Path -Parent ([IO.Path]::GetFullPath($TemplatePath))
        $baseDir = Split-Path -Parent $templateDir
        if ($baseDir) {
            return (Join-Path (Join-Path $baseDir $VmName) "$VmName.vmx")
        }
    }

    return "C:\VMware\$VmName\$VmName.vmx"
}

function Find-AcmCertArn([string]$AwsExe, [string]$Domain) {
    if (!$AwsExe -or [string]::IsNullOrWhiteSpace($Domain)) { return '' }
    $cleanDomain = $Domain.Trim().TrimEnd('.')

    try {
        $jsonText = @(
            Run-Native $AwsExe @(
                'acm', 'list-certificates'
                '--region', 'us-east-1'
                '--certificate-statuses', 'ISSUED'
                '--output', 'json'
                '--no-cli-pager'
            )
        ) -join "`n"

        $certs = @((ConvertFrom-Json $jsonText).CertificateSummaryList)
        if ($certs.Count -eq 0) { return '' }

        $match = $certs | Where-Object { $_.DomainName -ieq $cleanDomain } | Select-Object -First 1
        if (!$match) {
            $match = $certs | Where-Object { $_.DomainName -ieq "*.$cleanDomain" } | Select-Object -First 1
        }
        if (!$match) {
            $match = $certs | Where-Object {
                $sans = @($_.SubjectAlternativeNameSummaries)
                ($sans -contains $cleanDomain) -or ($sans -contains "*.$cleanDomain")
            } | Select-Object -First 1
        }

        if ($match) { return $match.CertificateArn }
    } catch {
        Write-Host '[INFO] ACM ARN auto-detection skipped (AWS credentials unavailable or query failed).'
    }

    return ''
}

function Get-PublicIpv4Cidr {
    $raw = ''
    $curl = Find-Exe 'curl.exe'
    if ($curl) {
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $out = & $curl -4 --noproxy '*' --fail --silent --connect-timeout 5 --max-time 12 'https://checkip.amazonaws.com' 2>$null
            if ($LASTEXITCODE -eq 0 -and $out) { $raw = ($out -join '').Trim() }
        } finally { $ErrorActionPreference = $old }
    }
    if (!$raw) {
        try {
            $raw = (Invoke-RestMethod -Uri 'https://checkip.amazonaws.com' -TimeoutSec 12).Trim()
        } catch {}
    }

    $parsed = $null
    if ($raw -and [System.Net.IPAddress]::TryParse($raw, [ref]$parsed) -and $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $bytes = $parsed.GetAddressBytes()
        $isPrivate = ($bytes[0] -eq 10) -or
                     ($bytes[0] -eq 127) -or
                     ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
                     ($bytes[0] -eq 192 -and $bytes[1] -eq 168) -or
                     ($bytes[0] -eq 169 -and $bytes[1] -eq 254)
        if (!$isPrivate) {
            return "$raw/32"
        }
    }

    return ''
}

try {
    Write-Host '=== Hotel Windows prerequisite setup ===' -ForegroundColor Cyan

    if ($Automation) {
        Write-Host '[MODE] GitHub Actions automation'
    } else {
        Write-Host '[MODE] Manual execution'
    }

    if ($Automation -and $ConfigureAws) {
        throw 'Interactive AWS configuration is disabled in automation mode.'
    }

    Refresh-Path

    # Terraform / AWS CLI / Git
    Ensure-Package 'terraform.exe' 'Hashicorp.Terraform' 'user'
    Ensure-Package 'aws.exe' 'Amazon.AWSCLI'

    if ($InstallGit -or $Automation) {
        Ensure-Package 'git.exe' 'Git.Git'
    }

    # OpenSSH Client
    $sshMissing = @(
        'ssh.exe'
        'scp.exe'
        'ssh-keygen.exe'
    ) | Where-Object {
        !(Find-Exe $_)
    }

    if ($sshMissing) {
        if (!(Test-Administrator)) {
            throw 'OpenSSH Client is missing. Install it once from an administrator PowerShell.'
        }

        Write-Host '[INSTALL] Windows OpenSSH Client'

        $cap = Get-WindowsCapability `
            -Online `
            -Name 'OpenSSH.Client~~~~0.0.1.0'

        if ($cap.State -ne 'Installed') {
            $result = Add-WindowsCapability `
                -Online `
                -Name 'OpenSSH.Client~~~~0.0.1.0'

            if ($result.RestartNeeded) {
                throw 'Restart Windows before continuing.'
            }
        }

        Refresh-Path
    }

    foreach ($name in @(
        'ssh.exe',
        'scp.exe',
        'ssh-keygen.exe'
    )) {
        if (!(Find-Exe $name)) {
            throw "$name is unavailable."
        }

        Write-Host "[OK] $name"
    }

    # Version check
    $tf = Find-Exe 'terraform.exe'
    $aws = Find-Exe 'aws.exe'
    $keygen = Find-Exe 'ssh-keygen.exe'

    $versionText = @(
        Run-Native $tf @('version','-json')
    ) -join "`n"

    $version = (
        $versionText | ConvertFrom-Json
    ).terraform_version

    if ([version]($version -replace '-.*$','') -lt [version]'1.10') {
        throw 'Terraform >= 1.10 is required. Upgrade Terraform.'
    }

    Write-Host "[OK] Terraform $version"

    Run-Native $aws @('--version')

    # Personal configuration
    if (!(Test-Path -LiteralPath $VarsFile -PathType Leaf)) {
        $example = Join-Path $root 'terraform.tfvars.example'

        if ($Automation) {
            throw "Personal terraform.tfvars not found: $VarsFile"
        }

        if (Test-Path -LiteralPath $example -PathType Leaf) {
            Copy-Item -LiteralPath $example -Destination $VarsFile
            Warn 'Created terraform.tfvars. Edit the placeholder values.'
        } else {
            throw 'terraform.tfvars.example not found.'
        }
    }

    Write-Host '[OK] terraform.tfvars found.'

    # ACM certificate ARN (us-east-1) auto-detection
    $domain = Read-PathSetting 'domain_name'
    $acmEntry = Get-VarsFileEntry 'acm_cert_arn_us_east_1'
    $acmArn = Read-PathSetting 'acm_cert_arn_us_east_1'
    $isValidArn = ($acmArn -match '^arn:aws:acm:us-east-1:\d{12}:certificate/[0-9a-fA-F-]{36}$') -and ($acmArn -notmatch '123456789012')

    if (!$isValidArn -and !(Test-Placeholder $domain)) {
        $detectedArn = Find-AcmCertArn -AwsExe $aws -Domain $domain
        if ($detectedArn) {
            $acmArn = $detectedArn
            Export-TfVar 'acm_cert_arn_us_east_1' $acmArn -UpdateVarsFile:$acmEntry.Found -NoPathNormalize
        }
    }

    if (!$acmArn -or (Test-Placeholder $acmArn)) {
        Check-Problem 'acm_cert_arn_us_east_1 not found. Issue a certificate in us-east-1 or set it manually.'
    } else {
        Write-Host "[OK] ACM certificate ARN: $acmArn"
    }

    # VMware configuration (auto-detect missing or placeholder local paths)
    $vmrunEntry = Get-VarsFileEntry 'vmware_vmrun'
    $vmrun = Read-PathSetting 'vmware_vmrun'
    if ((Test-Placeholder $vmrun) -or !(Test-Path -LiteralPath $vmrun -PathType Leaf)) {
        $detectedVmrun = Find-Vmrun
        if ($detectedVmrun) {
            $vmrun = To-TfPath $detectedVmrun
            Export-TfVar 'vmware_vmrun' $vmrun -UpdateVarsFile:$vmrunEntry.Found
        }
    }

    $targetEntry = Get-VarsFileEntry 'vmware_target_vmx'
    $target = Read-PathSetting 'vmware_target_vmx'

    $drTargetEntry = Get-VarsFileEntry 'vmware_dr_target_vmx'
    $drTarget = Read-PathSetting 'vmware_dr_target_vmx'

    $templateEntry = Get-VarsFileEntry 'vmware_template_vmx'
    $template = Read-PathSetting 'vmware_template_vmx'
    if ((Test-Placeholder $template) -or !(Test-Path -LiteralPath $template -PathType Leaf)) {
        $detectedTemplate = Find-RockyTemplateVmx -ExcludePaths @($target, $drTarget)
        if ($detectedTemplate) {
            $template = To-TfPath $detectedTemplate
            Export-TfVar 'vmware_template_vmx' $template -UpdateVarsFile:$templateEntry.Found
        }
    }

    if ((Test-Placeholder $target) -or ![IO.Path]::IsPathRooted($target)) {
        $detectedTarget = Resolve-SiblingVmx -TemplatePath $template -VmName 'Hotel-Grafana'
        if ($detectedTarget) {
            $target = To-TfPath $detectedTarget
            Export-TfVar 'vmware_target_vmx' $target -UpdateVarsFile:$targetEntry.Found
        }
    }

    $keyEntry = Get-VarsFileEntry 'vmware_ssh_private_key'
    $key = Read-PathSetting 'vmware_ssh_private_key'
    if ((Test-Placeholder $key) -or ![IO.Path]::IsPathRooted($key)) {
        $detectedKey = Find-SshPrivateKey
        if ($detectedKey) {
            $key = To-TfPath $detectedKey
            Export-TfVar 'vmware_ssh_private_key' $key -UpdateVarsFile:$keyEntry.Found
        }
    }

    $running = @()
    if (!$vmrun -or !(Test-Path -LiteralPath $vmrun -PathType Leaf)) {
        Check-Problem 'vmrun.exe not found. Check vmware_vmrun.'
    } else {
        Write-Host "[OK] vmrun.exe found: $vmrun"

        try {
            $running = @(Run-Native $vmrun @('-T','ws','list'))
        } catch {
            Check-Problem 'vmrun list failed.'
        }
    }

    if ($DeployAction -ne 'destroy') {
        if (!$template -or !(Test-Path -LiteralPath $template -PathType Leaf)) {
            Check-Problem 'Rocky template VMX not found. Set vmware_template_vmx in terraform.tfvars.'
        } else {
            Write-Host "[OK] Rocky template VMX found: $template"
        }

        if ($template) {
            $templateWin = [IO.Path]::GetFullPath($template)
            if ($running -contains $templateWin) {
                Check-Problem 'Power off the Rocky template first.'
            }
        }
    }

    if (!$target -or ![IO.Path]::IsPathRooted($target)) {
        Check-Problem 'Set an absolute vmware_target_vmx path.'
    } else {
        $targetFull = [IO.Path]::GetFullPath($target)

        if ($template) {
            $templateFull = [IO.Path]::GetFullPath($template)

            if ($templateFull -eq $targetFull) {
                throw 'Template and target VMX paths must differ.'
            }
        }

        $targetDir = Split-Path -Parent $target

        if (
            $DeployAction -ne 'destroy' -and
            (Test-Path -LiteralPath $targetDir)
        ) {
            Warn 'Grafana target directory exists. Verify Terraform state before deployment.'
        }
    }

    # SSH private key (Windows -> VMware guests)
    if (
        !$key -or
        $key -match 'YOUR_USER' -or
        ![IO.Path]::IsPathRooted($key)
    ) {
        Check-Problem 'Set vmware_ssh_private_key.'
    } elseif (Test-Path -LiteralPath $key -PathType Leaf) {
        Write-Host "[OK] SSH private key exists: $key"
    } else {
        Write-Host "[INFO] SSH key will be prepared by the VMware script: $key"
    }

    # =====================================================================
    # Hybrid DR DB auto-detection (Hotel-DR-DB VM, DR SSH Key, Public IPv4)
    # =====================================================================
    $enableDr = Read-BoolSetting 'enable_dr' $true
    if ($enableDr) {
        Write-Host '[INFO] Hybrid DR (Bastion + Hotel-DR-DB) is enabled.'

        # 1. Hotel-DR-DB target VMX path
        if ((Test-Placeholder $drTarget) -or ![IO.Path]::IsPathRooted($drTarget)) {
            $detectedDrTarget = Resolve-SiblingVmx -TemplatePath $template -VmName 'Hotel-DR-DB'
            if ($detectedDrTarget) {
                $drTarget = To-TfPath $detectedDrTarget
                Export-TfVar 'vmware_dr_target_vmx' $drTarget -UpdateVarsFile:$drTargetEntry.Found
            }
        }
        if ($drTarget -and [IO.Path]::IsPathRooted($drTarget)) {
            $drTargetDir = Split-Path -Parent $drTarget
            if ($DeployAction -ne 'destroy' -and (Test-Path -LiteralPath $drTargetDir)) {
                Warn 'DR DB target directory exists. Verify Terraform state before deployment.'
            }
            Write-Host "[OK] DR DB target VMX: $drTarget"
        } else {
            Check-Problem 'Set an absolute vmware_dr_target_vmx path.'
        }

        # 2. Dedicated DR SSH keypair (Hotel-DR-DB -> AWS DR Bastion)
        $drKeyEntry = Get-VarsFileEntry 'dr_ssh_private_key'
        $drKey = Read-PathSetting 'dr_ssh_private_key'
        if ((Test-Placeholder $drKey) -or ![IO.Path]::IsPathRooted($drKey)) {
            $drKey = To-TfPath (Join-Path (Join-Path $env:USERPROFILE '.ssh') 'hotel-dr-ed25519')
            Export-TfVar 'dr_ssh_private_key' $drKey -UpdateVarsFile:$drKeyEntry.Found
        }

        $drKeyWin = [IO.Path]::GetFullPath($drKey)
        if (!(Test-Path -LiteralPath $drKeyWin -PathType Leaf) -and $DeployAction -ne 'destroy') {
            New-Item -ItemType Directory -Path (Split-Path -Parent $drKeyWin) -Force | Out-Null
            Write-Host "[AUTO] Generating dedicated DR SSH key: $drKey"
            $proc = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -f "' + $drKeyWin + '"') -Wait -PassThru -NoNewWindow
            if ($proc.ExitCode -ne 0 -or !(Test-Path -LiteralPath $drKeyWin -PathType Leaf)) {
                throw 'Failed to generate DR SSH keypair.'
            }
        }

        $drPubEntry = Get-VarsFileEntry 'dr_public_key'
        $drPub = Read-PathSetting 'dr_public_key'
        if ((Test-Placeholder $drPub) -and (Test-Path -LiteralPath $drKeyWin -PathType Leaf)) {
            $drPubFile = $drKeyWin + '.pub'
            if (Test-Path -LiteralPath $drPubFile -PathType Leaf) {
                $drPub = (Get-Content -LiteralPath $drPubFile -Raw).Trim()
            } else {
                $drPub = (& $keygen -y -f $drKeyWin).Trim()
            }
            if ($drPub -match '^ssh-ed25519\s+[A-Za-z0-9+/=]+') {
                Export-TfVar 'dr_public_key' $drPub -UpdateVarsFile:$drPubEntry.Found -NoPathNormalize
            }
        }
        if ($DeployAction -ne 'destroy') {
            if ($drPub -match '^ssh-ed25519\s+[A-Za-z0-9+/=]+') {
                Write-Host "[OK] DR SSH public key ready ($drKey.pub)"
            } else {
                Check-Problem 'dr_public_key could not be resolved.'
            }
        }

        # 3. Public IPv4 /32 auto-detection for DR Bastion SG
        $drCidrEntry = Get-VarsFileEntry 'dr_source_cidr'
        $drCidr = Read-PathSetting 'dr_source_cidr'
        $hasManualCidr = ($drCidrEntry.Found -and !(Test-Placeholder $drCidr) -and ($drCidr -match '^\d{1,3}(\.\d{1,3}){3}/32$'))
        if (!$hasManualCidr) {
            $detectedCidr = Get-PublicIpv4Cidr
            if ($detectedCidr) {
                $drCidr = $detectedCidr
                Export-TfVar 'dr_source_cidr' $drCidr -UpdateVarsFile:$drCidrEntry.Found -NoPathNormalize
            } elseif ($DeployAction -eq 'destroy') {
                $drCidr = '192.0.2.1/32'
                Export-TfVar 'dr_source_cidr' $drCidr -NoPathNormalize
            }
        }
        if ($drCidr -match '^\d{1,3}(\.\d{1,3}){3}/32$') {
            Write-Host "[OK] DR Bastion SSH allowlist IP: $drCidr"
        } else {
            Check-Problem 'Could not detect public IPv4 /32 for dr_source_cidr. Check internet connection or set dr_source_cidr manually.'
        }

        # 4. Replication password check
        if ($DeployAction -ne 'destroy') {
            $replPwd = Read-PathSetting 'dr_replication_password'
            if ((Test-Placeholder $replPwd) -or $replPwd.Length -lt 8 -or $replPwd.Length -gt 32 -or ($replPwd -notmatch '^[ -~]+$')) {
                Check-Problem "Set dr_replication_password (8-32 printable ASCII chars) in $VarsFile (or set enable_dr = false)."
            } else {
                Write-Host '[OK] dr_replication_password configured.'
            }
        }
    } else {
        Write-Host '[INFO] Hybrid DR disabled (enable_dr = false).'
    }

    # AWS authentication
    if ($Automation) {
        Write-Host '[SKIP] AWS authentication is handled by the workflow.'
    } else {
        if ($ConfigureAws) {
            Run-Native $aws @('configure')
        }

        try {
            $null = Run-Native $aws @(
                'sts'
                'get-caller-identity'
                '--region','ap-northeast-2'
                '--no-cli-pager'
                '--cli-connect-timeout','10'
                '--cli-read-timeout','10'
            )

            Write-Host '[OK] AWS authentication'
        } catch {
            Warn 'AWS authentication failed.'
        }
    }

    # Export executable paths to subsequent GitHub Actions steps
    if ($Automation -and $env:GITHUB_PATH) {
        $toolPaths = @(
            'terraform.exe'
            'aws.exe'
            'git.exe'
            'ssh.exe'
            'scp.exe'
            'ssh-keygen.exe'
        ) | ForEach-Object {
            $exe = Find-Exe $_

            if ($exe) {
                Split-Path -Parent $exe
            }
        }

        $toolPaths |
            Select-Object -Unique |
            Out-File -FilePath $env:GITHUB_PATH `
                -Encoding utf8 -Append
    }

    Write-Host "=== Setup finished: $($warnings.Count) warning(s) ===" -ForegroundColor Cyan
    Write-Host 'No Terraform deployment commands were executed.'

} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
