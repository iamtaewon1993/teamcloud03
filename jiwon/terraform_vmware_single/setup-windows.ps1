# Hotel Terraform - Windows prerequisites only (Windows PowerShell 5.1+).
# Run from an elevated PowerShell under the Windows account that will run Terraform.
[CmdletBinding()]
param([switch]$InstallGit, [switch]$ConfigureAws)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$warnings = New-Object 'System.Collections.Generic.List[string]'
function Warn([string]$Message) {
    $warnings.Add($Message)
    Write-Warning $Message
}
function Refresh-Path {
    $paths = @($env:Path, [Environment]::GetEnvironmentVariable('Path','Machine'), [Environment]::GetEnvironmentVariable('Path','User'),
        "$env:ProgramFiles\Amazon\AWSCLIV2", "$env:ProgramFiles\Git\cmd", "$env:LOCALAPPDATA\Microsoft\WinGet\Links", "$env:SystemRoot\System32\OpenSSH")
    $env:Path = (($paths -join ';') -split ';' | Where-Object { $_ } | Select-Object -Unique) -join ';'
}
function Find-Exe([string]$Name) {
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
}
function Run-Native([string]$Exe, [string[]]$Arguments) {
    # Native programs may write ordinary diagnostic text to stderr in PS 5.1.
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Exe @Arguments
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    if ($code -ne 0) { throw "$Exe failed (exit $code)." }
}
function Ensure-Package([string]$ExeName,[string]$PackageId) {
    Refresh-Path
    if (Find-Exe $ExeName) { Write-Host "[OK] $ExeName already installed."; return }
    $winget = Find-Exe 'winget.exe'
    if (!$winget) { throw 'WinGet not found. Install/update Microsoft App Installer, reopen PowerShell and retry.' }
    Write-Host "[INSTALL] $PackageId"
    Run-Native $winget @('install','--id',$PackageId,'--exact','--source','winget','--accept-package-agreements','--accept-source-agreements','--disable-interactivity')
    Refresh-Path
    if (!(Find-Exe $ExeName)) { throw "$ExeName is not on PATH yet. Reopen PowerShell and rerun this script." }
}
# Read only simple quoted path variables, never print credential fields.
# Complex HCL expressions are deliberately not parsed here.
function Read-PathSetting([string]$Name,[string]$Default='') {
    $override = [Environment]::GetEnvironmentVariable("TF_VAR_$Name")
    $value = $override
    if (!$value) { $value = $Default }
    if (Test-Path -LiteralPath $varsFile -PathType Leaf) {
        $pattern = '^\s*' + [regex]::Escape($Name) + '\s*=\s*"([^"\r\n]+)"\s*(?:#.*)?$'
        foreach ($line in Get-Content -LiteralPath $varsFile -Encoding UTF8 -Encoding UTF8) {
            if ($line -match $pattern) { $value = $Matches[1]; break }
        }
    }
    return $value
}
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Open PowerShell as Administrator and run again.' }
    Write-Host '=== Hotel Windows prerequisite setup ===' -ForegroundColor Cyan
    Refresh-Path
    Ensure-Package 'terraform.exe' 'Hashicorp.Terraform'
    Ensure-Package 'aws.exe' 'Amazon.AWSCLI'
    if ($InstallGit) { Ensure-Package 'git.exe' 'Git.Git' }
    else { Write-Host '[SKIP] Git (optional; use -InstallGit for GitHub preparation).' }
    $sshMissing = @('ssh.exe','scp.exe','ssh-keygen.exe') | Where-Object { !(Find-Exe $_) }
    if ($sshMissing) {
        Write-Host '[INSTALL] Windows OpenSSH Client'
        $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0'
        if ($cap.State -ne 'Installed') {
            $result = Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0'
            if ($result.RestartNeeded) { throw 'OpenSSH installation requires a restart. Restart Windows and rerun.' }
        }
        Refresh-Path
    }
    foreach ($name in @('ssh.exe','scp.exe','ssh-keygen.exe')) {
        if (!(Find-Exe $name)) { throw "$name is unavailable. Reopen PowerShell and rerun." }
        Write-Host "[OK] $name"
    }
    $tf = Find-Exe 'terraform.exe'
    $aws = Find-Exe 'aws.exe'
    $versionText = @(Run-Native $tf @('version','-json')) -join "`n"
    $version = ($versionText | ConvertFrom-Json).terraform_version
    if ([version]($version -replace '-.*$','') -lt [version]'1.4') { throw 'Terraform >= 1.4 is required. Upgrade Terraform and retry.' }
    Write-Host "[OK] Terraform $version"
    Run-Native $aws @('--version')
    if ($InstallGit) { Run-Native (Find-Exe 'git.exe') @('--version') }
    $varsFile = Join-Path $root 'terraform.tfvars'
    $example = Join-Path $root 'terraform.tfvars.example'
    if (!(Test-Path -LiteralPath $varsFile) -and (Test-Path -LiteralPath $example -PathType Leaf)) {
        Copy-Item -LiteralPath $example -Destination $varsFile
        Warn 'Created terraform.tfvars from the example. Edit all placeholders and PC-specific paths before Terraform.'
    }
    if (!(Test-Path -LiteralPath $varsFile -PathType Leaf)) { Warn 'terraform.tfvars not found; prepare it before Terraform.' }
    $vmrun = Read-PathSetting 'vmware_vmrun' 'C:/Program Files (x86)/VMware/VMware Workstation/vmrun.exe'
    $template = Read-PathSetting 'vmware_template_vmx'
    $target = Read-PathSetting 'vmware_target_vmx'
    $key = Read-PathSetting 'vmware_ssh_private_key'
    if (!(Test-Path -LiteralPath $vmrun -PathType Leaf)) { Warn 'vmrun.exe not found at vmware_vmrun. Install VMware Workstation or correct the path in terraform.tfvars.' }
    else {
        Write-Host '[OK] vmrun.exe found.'
        try {
            $running = @(Run-Native $vmrun @('-T','ws','list'))
            if ($template -and ($running -contains ($template -replace '/','\'))) { Warn 'Power off the Rocky template before Terraform.' }
        } catch { Warn 'vmrun list failed. Check VMware installation and current Windows account permissions.' }
    }
    if (!$template -or !(Test-Path -LiteralPath $template -PathType Leaf)) { Warn 'Rocky template VMX not found. Set vmware_template_vmx.' }
    else { Write-Host '[OK] Rocky template VMX found.' }
    if ($target -and [IO.Path]::IsPathRooted($target)) {
        $targetDir = Split-Path -Parent $target
        if (Test-Path -LiteralPath $targetDir) { Warn 'Target VM directory already exists. Fresh clone needs a new directory. Never delete existing VM/state blindly.' }
        if ($template -and ([IO.Path]::GetFullPath($template) -eq [IO.Path]::GetFullPath($target))) { Warn 'Template and target VMX paths must differ.' }
    } else { Warn 'Set vmware_target_vmx to an absolute path in a NEW directory.' }
    if (!$key -or $key -match 'YOUR_USER' -or ![IO.Path]::IsPathRooted($key)) { Warn 'Set vmware_ssh_private_key to your Windows absolute key path. Terraform will generate the key if missing.' }
    elseif (Test-Path -LiteralPath $key -PathType Leaf) { Write-Host '[OK] SSH private key exists (not modified).' }
    else { Write-Host '[INFO] SSH key will be generated by the existing Terraform VMware script.' }
    Write-Host '[MANUAL] VMware NAT + host virtual adapter + DHCP, Rocky open-vm-tools/sshd, and internet access must be ready.'
    if ($ConfigureAws) { Run-Native $aws @('configure') }
    try {
        $null = Run-Native $aws @('sts','get-caller-identity','--region','ap-northeast-2','--no-cli-pager','--cli-connect-timeout','10','--cli-read-timeout','10')
        Write-Host '[OK] AWS credentials respond to STS. Verify account and deployment permissions separately.'
    } catch { Warn 'AWS authentication failed. Run aws configure or aws sso login (as appropriate), then retry.' }
    Write-Host "=== Setup finished: $($warnings.Count) warning(s) ===" -ForegroundColor Cyan
    if ($warnings.Count) { Write-Host 'Resolve warnings before manually running Terraform.' -ForegroundColor Yellow }
    Write-Host 'No Terraform deployment commands were executed. Review terraform.tfvars and start Terraform manually when ready.'
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
