param([Parameter(Mandatory=$true)][ValidateSet('Create','Configure','Destroy')][string]$Action)
$ErrorActionPreference = 'Stop'
$vmrun = $env:TF_VMRUN
$target = [IO.Path]::GetFullPath($env:TF_TARGET)
$dir = Split-Path -Parent $target
$marker = Join-Path $dir '.terraform-grafana-owner'
$known = Join-Path $dir '.grafana-known-hosts'
function Invoke-VMRun {
    param([string[]]$Arguments)
    $result = & $vmrun -T ws @Arguments
    if ($LASTEXITCODE -ne 0) { throw "vmrun failed: $($Arguments[0])" }
    return $result
}
function Assert-Owned {
    if (!(Test-Path -LiteralPath $marker) -or ((Get-Content -LiteralPath $marker -Raw).Trim() -ne $env:TF_OWNER)) {
        throw 'Ownership marker missing or different; refusing to change/delete VM.'
    }
}
function Is-Running {
    $running = @(Invoke-VMRun -Arguments @('list'))
    return ($running -contains $target)
}
if ($Action -eq 'Create') {
    $source = [IO.Path]::GetFullPath($env:TF_TEMPLATE)
    if ($source -eq $target -or (Test-Path -LiteralPath $dir)) { throw 'Target must be a new VM directory; never use an existing VM.' }
    if (@(Invoke-VMRun -Arguments @('list')) -contains $source) { throw 'Power off the template first.' }
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        Invoke-VMRun -Arguments @('clone',$source,$target,'full','-cloneName=Hotel-Grafana') | Out-Null
        Set-Content -LiteralPath $marker -Value $env:TF_OWNER -Encoding ASCII
        Invoke-VMRun -Arguments @('start',$target,'nogui') | Out-Null
    } catch { throw 'Clone/start failed. Check the new target directory and VMware UI; do not delete the template. Manual cleanup may be needed.' }
    exit 0
}
if ($Action -eq 'Destroy') {
    if (!(Test-Path -LiteralPath $dir)) { exit 0 }
    Assert-Owned
    if (Test-Path -LiteralPath $target) {
        if (Is-Running) { Invoke-VMRun -Arguments @('stop',$target,'soft') | Out-Null }
        Invoke-VMRun -Arguments @('deleteVM',$target) | Out-Null
    }
    foreach ($file in @($known,$marker)) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force } }
    if ((Test-Path -LiteralPath $dir) -and @(Get-ChildItem -LiteralPath $dir -Force).Count -eq 0) { Remove-Item -LiteralPath $dir }
    exit 0
}
Assert-Owned
if (!(Is-Running)) { Invoke-VMRun -Arguments @('start',$target,'nogui') | Out-Null }
# Windows PowerShell 5.1 treats native stderr as ErrorRecord; test exit codes instead.
function Invoke-Probe {
    param([string]$Exe,[string[]]$Arguments)
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $null = & $Exe @Arguments 2>&1
        return ($LASTEXITCODE -eq 0)
    } finally { $ErrorActionPreference = $old }
}
$ssh = (Get-Command ssh.exe -ErrorAction Stop).Source
$scp = (Get-Command scp.exe -ErrorAction Stop).Source
$keygen = (Get-Command ssh-keygen.exe -ErrorAction Stop).Source
$key = $env:TF_SSH_KEY
if (!(Test-Path -LiteralPath $key)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $key) -Force | Out-Null
    # Windows PowerShell 5.1 needs explicit quoted empty argument for ssh-keygen.
    $proc = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -f "' + $key + '"') -Wait -PassThru -NoNewWindow
    if ($proc.ExitCode -ne 0 -or !(Test-Path -LiteralPath $key)) { throw 'SSH key generation failed.' }
}
# Read the paired public key; derive it if the .pub file is missing.
if (!(Test-Path -LiteralPath ($key + '.pub'))) {
    $pub = & $keygen -y -f $key
    if ($LASTEXITCODE -ne 0) { throw 'Cannot derive public key; load passphrase-protected key into agent or provide its .pub file.' }
} else { $pub = (Get-Content -LiteralPath ($key + '.pub') -Raw).Trim() }
if ($pub -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+(?: [^\r\n]*)?$|^ssh-rsa [A-Za-z0-9+/=]+(?: [^\r\n]*)?$') { throw 'Invalid SSH public key.' }
$pub64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pub.Trim()))
$user = $env:TF_SSH_USER
if ($user -notmatch '^[a-z_][a-z0-9_-]*$') { throw 'Invalid SSH username.' }
$bootstrap = @'
set -eu
user=__USER__
key=$(printf %s __PUB64__ | base64 -d)
entry=$(getent passwd "$user")
home=$(printf '%s' "$entry" | cut -d: -f6)
group=$(id -gn "$user")
install -d -m 0700 -o "$user" -g "$group" "$home/.ssh"
touch "$home/.ssh/authorized_keys"
grep -Fqx -- "$key" "$home/.ssh/authorized_keys" || printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
chown "$user:$group" "$home/.ssh/authorized_keys"
chmod 0600 "$home/.ssh/authorized_keys"
command -v restorecon >/dev/null && restorecon -RF "$home/.ssh" || true
if [ "$user" = root ]; then
    # Keep password SSH disabled for root; only enable public-key authentication.
    if ! grep -Eq '^Include[[:space:]]+/etc/ssh/sshd_config.d/\*\.conf' /etc/ssh/sshd_config; then
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi
    install -d -m 0755 /etc/ssh/sshd_config.d
    printf 'PermitRootLogin prohibit-password\nPubkeyAuthentication yes\n' > /etc/ssh/sshd_config.d/00-grafana-terraform.conf
else
    printf '%s ALL=(root) NOPASSWD: ALL\n' "$user" > /etc/sudoers.d/90-grafana-terraform
    chmod 0440 /etc/sudoers.d/90-grafana-terraform
    visudo -cf /etc/sudoers.d/90-grafana-terraform >/dev/null
fi
/usr/sbin/sshd -t
systemctl enable --now sshd
systemctl reload sshd
'@
$bootstrap = $bootstrap.Replace('__USER__',$user).Replace('__PUB64__',$pub64) -replace "`r",''
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bootstrap))
$guestCommand = "echo $encoded | base64 -d | /bin/bash"
$guestReady = $false
for ($i=0; $i -lt 24; $i++) {
    # vmrun requires guest password as a process argument; never print it.
    if (Invoke-Probe -Exe $vmrun -Arguments @('-T','ws','-gu','root','-gp',$env:TF_GUEST_ROOT_PASSWORD,'runProgramInGuest',$target,'/bin/bash','-c',$guestCommand)) { $guestReady = $true; break }
    Start-Sleep -Seconds 5
}
if (!$guestReady) { throw 'VMware guest bootstrap failed. Check open-vm-tools, root guest password, existing SSH user and sshd/sudo packages. See guest console logs.' }
$opts = @('-i',$key,'-o','BatchMode=yes','-o','IdentitiesOnly=yes','-o','ConnectTimeout=5','-o','StrictHostKeyChecking=accept-new','-o',('UserKnownHostsFile="' + ($known -replace '\\','/') + '"'),'-o','HostKeyAlias=hotel-grafana-local','-o','LogLevel=ERROR')
$ready = $false
for ($i=0; $i -lt 90; $i++) {
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $ip = (& $vmrun -T ws getGuestIPAddress $target 2>$null | Select-Object -Last 1)
        $ipExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    if ($ipExit -eq 0 -and $ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
        $remote = "$user@$ip"
        if (Invoke-Probe -Exe $ssh -Arguments ($opts + @($remote,'sudo -n true'))) { $ready = $true; break }
    }
    Start-Sleep -Seconds 5
}
if (!$ready) { throw 'Guest SSH/sudo not ready after automatic bootstrap. Check key/passphrase, sshd effective configuration, firewall and NAT.' }
$ErrorActionPreference = 'Continue'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('grafana-' + [guid]::NewGuid().ToString('N') + '.json')
$remoteDir = (& $ssh @opts $remote 'umask 077; mktemp -d /tmp/grafana-tf.XXXXXXXX')
if ($LASTEXITCODE -ne 0 -or $remoteDir -notmatch '^/tmp/grafana-tf\.[a-zA-Z0-9]+$') { throw 'Cannot create guest staging directory.' }
try {
    $text = [IO.File]::ReadAllText((Join-Path $env:TF_SCRIPT_DIR 'dashboard.json'))
    $text = $text.Replace('__ASG__',$env:TF_ASG).Replace('__RDS__',$env:TF_RDS).Replace('__ALB__',$env:TF_ALB).Replace('__REGION__',$env:TF_REGION).Replace('__NAMESPACE__',$env:TF_NAMESPACE)
    [IO.File]::WriteAllText($tmp,$text,([System.Text.UTF8Encoding]::new($false)))
    & $scp @opts (Join-Path $env:TF_SCRIPT_DIR 'grafana-setup.sh') "${remote}:$remoteDir/setup.sh"
    if ($LASTEXITCODE -ne 0) { throw 'Setup script transfer failed.' }
    & $scp @opts $tmp "${remote}:$remoteDir/dashboard.json"
    if ($LASTEXITCODE -ne 0) { throw 'Dashboard transfer failed.' }
    # Check that both staged files arrived intact before sending any credentials.
    foreach ($entry in @(@{ Local=(Join-Path $env:TF_SCRIPT_DIR 'grafana-setup.sh'); Remote='setup.sh' }, @{ Local=$tmp; Remote='dashboard.json' })) {
        $expected = (Get-FileHash -Algorithm SHA256 -LiteralPath $entry.Local).Hash.ToLowerInvariant()
        $hashOutput = @(& $ssh @opts $remote "sha256sum $remoteDir/$($entry.Remote)")
        $hashExit = $LASTEXITCODE
        if ($hashExit -ne 0 -or $hashOutput.Count -ne 1 -or (($hashOutput[0] -split '\s+')[0] -ne $expected)) {
            throw "Staged file checksum mismatch: $($entry.Remote)"
        }
    }
    # Secrets travel only via encrypted SSH stdin, not command-line arguments or files on host.
    $payload = $env:TF_GRAFANA_PAYLOAD
    if ([string]::IsNullOrWhiteSpace($payload)) { throw 'Grafana payload is empty.' }
    try { $null = [Convert]::FromBase64String($payload) } catch { throw 'Terraform Grafana payload is not valid Base64.' }
    $previousEncoding = $OutputEncoding
    try {
        $OutputEncoding = [System.Text.Encoding]::ASCII
        $setupOutput = @($payload | & $ssh @opts $remote "sudo -n bash $remoteDir/setup.sh $remoteDir/dashboard.json")
        $setupExit = $LASTEXITCODE
    } finally { $OutputEncoding = $previousEncoding; Remove-Variable payload -ErrorAction SilentlyContinue }
    if ($setupExit -ne 0 -or $setupOutput -notcontains 'GRAFANA_SETUP_OK') {
        throw 'Grafana setup failed or completion marker missing. Check /var/log/hotel-grafana-setup.log on the guest.'
    }
    # Independent SSH call: ensure files still exist after setup process exits.
    $verifyOutput = @(& $ssh @opts $remote "sudo -n bash $remoteDir/setup.sh --verify-files")
    $verifyExit = $LASTEXITCODE
    if ($verifyExit -ne 0 -or $verifyOutput -notcontains 'GRAFANA_FILES_OK') {
        throw 'Grafana post-setup file validation failed. Check guest configuration files.'
    }
    Write-Host "Grafana URL: http://${ip}:3000/d/project-monitoring"
} catch {
    # Terminate explicitly so native cleanup cannot turn a failed setup into success.
    Write-Error -Message "Grafana configure failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
} finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    & $ssh @opts $remote "rm -f $remoteDir/setup.sh $remoteDir/dashboard.json; rmdir $remoteDir" | Out-Null
}

exit 0
