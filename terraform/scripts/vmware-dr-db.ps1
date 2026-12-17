param([Parameter(Mandatory=$true)][ValidateSet('Create','Configure','Destroy')][string]$Action)
$ErrorActionPreference = 'Stop'
$vmrun  = $env:TF_VMRUN
$target = [IO.Path]::GetFullPath($env:TF_TARGET)
$dir    = Split-Path -Parent $target
if ($Action -eq 'Destroy' -and -not (Test-Path -LiteralPath $dir)) {
    Write-Host "[INFO] Target directory not found on this host ($dir). Skipping local VM cleanup."
    exit 0
}
$marker = [IO.Path]::Combine($dir, '.terraform-dr-db-owner')
$known  = Join-Path $dir '.dr-db-known-hosts'

function Invoke-VMRun {
    param([string[]]$Arguments)
    $result = & $vmrun -T ws @Arguments
    if ($LASTEXITCODE -ne 0) { throw "vmrun failed: $($Arguments[0])" }
    return $result
}

function Assert-Owned {
    if (!(Test-Path -LiteralPath $marker) -or ((Get-Content -LiteralPath $marker -Raw).Trim() -ne $env:TF_OWNER)) {
        throw 'Ownership marker missing or different; refusing to change/delete DR DB VM.'
    }
}

function Is-Running {
    $running = @(Invoke-VMRun -Arguments @('list'))
    return ($running -contains $target)
}

if ($Action -eq 'Create') {
    $source = [IO.Path]::GetFullPath($env:TF_TEMPLATE)
    if ($source -eq $target -or (Test-Path -LiteralPath $dir)) {
        throw 'DR DB target must be a new VM directory; never use an existing VM.'
    }
    if (@(Invoke-VMRun -Arguments @('list')) -contains $source) {
        throw 'Power off the Rocky template first.'
    }
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        Invoke-VMRun -Arguments @('clone',$source,$target,'full','-cloneName=Hotel-DR-DB') | Out-Null
        Set-Content -LiteralPath $marker -Value $env:TF_OWNER -Encoding ASCII
        Invoke-VMRun -Arguments @('start',$target,'nogui') | Out-Null
    } catch {
        throw 'DR DB VM clone/start failed. Check the target directory and VMware UI; do not delete the template.'
    }
    exit 0
}

if ($Action -eq 'Destroy') {
    if (!(Test-Path -LiteralPath $dir)) { exit 0 }
    Assert-Owned
    if (Test-Path -LiteralPath $target) {
        if (Is-Running) { Invoke-VMRun -Arguments @('stop',$target,'soft') | Out-Null }
        Invoke-VMRun -Arguments @('deleteVM',$target) | Out-Null
    }
    foreach ($file in @($known,$marker)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
    }
    if ((Test-Path -LiteralPath $dir) -and @(Get-ChildItem -LiteralPath $dir -Force).Count -eq 0) {
        Remove-Item -LiteralPath $dir
    }
    exit 0
}

# =========================================================================
# Action: Configure
# =========================================================================
Assert-Owned
if (!(Is-Running)) { Invoke-VMRun -Arguments @('start',$target,'nogui') | Out-Null }

function Invoke-Probe {
    param([string]$Exe,[string[]]$Arguments)
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $null = & $Exe @Arguments 2>&1
        return ($LASTEXITCODE -eq 0)
    } finally { $ErrorActionPreference = $old }
}

function Find-AwsExe {
    $cmd = Get-Command aws.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path $env:ProgramFiles 'Amazon\AWSCLIV2\aws.exe'
    if (Test-Path -LiteralPath $fallback -PathType Leaf) { return $fallback }
    throw 'aws.exe not found; required for SSM Bastion host key verification.'
}

function Get-BastionHostKeyViaSsm {
    param(
        [string]$AwsExe,
        [string]$Region,
        [string]$InstanceId
    )
    Write-Host "[DR] Waiting for DR Bastion ($InstanceId) SSM agent to come Online..."
    $ssmOnline = $false
    for ($i = 0; $i -lt 60; $i++) {
        $old = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $infoJson = (& $AwsExe ssm describe-instance-information --region $Region --no-cli-pager --filters "Key=InstanceIds,Values=$InstanceId" --output json 2>$null) -join "`n"
            $exitCode = $LASTEXITCODE
        } finally { $ErrorActionPreference = $old }

        if ($exitCode -eq 0 -and $infoJson) {
            try {
                $info = ($infoJson | ConvertFrom-Json).InstanceInformationList | Select-Object -First 1
                if ($info -and $info.PingStatus -eq 'Online') {
                    $ssmOnline = $true
                    break
                }
            } catch {}
        }
        Start-Sleep -Seconds 5
    }
    if (!$ssmOnline) {
        throw "DR Bastion ($InstanceId) did not register Online with AWS SSM within 5 minutes."
    }

    Write-Host "[DR] Fetching verified ED25519 host key and PermitOpen status via AWS SSM..."
    $ssmParamsFile = Join-Path ([IO.Path]::GetTempPath()) ('ssm-params-' + [guid]::NewGuid().ToString('N') + '.json')
    $ssmObj = @{
        commands = @(
            'test -f /etc/ssh/sshd_config.d/99-hotel-dr.conf && grep -q "^PermitOpen " /etc/ssh/sshd_config.d/99-hotel-dr.conf && cat /etc/ssh/ssh_host_ed25519_key.pub'
        )
    }
    [IO.File]::WriteAllText($ssmParamsFile, ($ssmObj | ConvertTo-Json -Compress), ([System.Text.UTF8Encoding]::new($false)))

    try {
        for ($attempt = 1; $attempt -le 12; $attempt++) {
            $old = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $cmdId = (& $AwsExe ssm send-command --region $Region --no-cli-pager --document-name 'AWS-RunShellScript' --instance-ids $InstanceId --parameters ("file://$ssmParamsFile") --query 'Command.CommandId' --output text 2>$null)
                $sendExit = $LASTEXITCODE
            } finally { $ErrorActionPreference = $old }

            if ($sendExit -eq 0 -and $cmdId) {
                $cmdId = ($cmdId | Select-Object -Last 1).Trim()
                for ($poll = 0; $poll -lt 24; $poll++) {
                    Start-Sleep -Seconds 3
                    $old = $ErrorActionPreference
                    try {
                        $ErrorActionPreference = 'Continue'
                        $invJson = (& $AwsExe ssm get-command-invocation --region $Region --no-cli-pager --command-id $cmdId --instance-id $InstanceId --output json 2>$null) -join "`n"
                        $invExit = $LASTEXITCODE
                    } finally { $ErrorActionPreference = $old }

                    if ($invExit -eq 0 -and $invJson) {
                        $inv = $invJson | ConvertFrom-Json
                        if ($inv.Status -eq 'Success') {
                            $line = ($inv.StandardOutputContent -split "`r?`n" | Where-Object { $_ -match '^ssh-ed25519\s+[A-Za-z0-9+/=]+' } | Select-Object -First 1)
                            if ($line) {
                                $parts = $line.Trim() -split '\s+'
                                if ($parts.Count -ge 2) {
                                    return "$($parts[0]) $($parts[1])"
                                }
                            }
                        } elseif ($inv.Status -in @('Failed','TimedOut','Cancelled')) {
                            break
                        }
                    }
                }
            }
            Start-Sleep -Seconds 5
        }
    } finally {
        Remove-Item -LiteralPath $ssmParamsFile -Force -ErrorAction SilentlyContinue
    }
    throw "Failed to fetch verified ED25519 host key from DR Bastion ($InstanceId) via SSM. Check Bastion user_data."
}

$ssh    = (Get-Command ssh.exe -ErrorAction Stop).Source
$scp    = (Get-Command scp.exe -ErrorAction Stop).Source
$keygen = (Get-Command ssh-keygen.exe -ErrorAction Stop).Source
$awsExe = Find-AwsExe

# 1. Host -> Guest SSH key preparation
$key = $env:TF_SSH_KEY
if (!(Test-Path -LiteralPath $key)) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $key) -Force | Out-Null
    $proc = Start-Process -FilePath $keygen -ArgumentList ('-q -t ed25519 -N "" -f "' + $key + '"') -Wait -PassThru -NoNewWindow
    if ($proc.ExitCode -ne 0 -or !(Test-Path -LiteralPath $key)) { throw 'SSH key generation failed.' }
}
if (!(Test-Path -LiteralPath ($key + '.pub'))) {
    $pub = & $keygen -y -f $key
    if ($LASTEXITCODE -ne 0) { throw 'Cannot derive public key.' }
} else {
    $pub = (Get-Content -LiteralPath ($key + '.pub') -Raw).Trim()
}
if ($pub -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+(?: [^\r\n]*)?$|^ssh-rsa [A-Za-z0-9+/=]+(?: [^\r\n]*)?$') {
    throw 'Invalid host->guest SSH public key.'
}
$pub64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pub.Trim()))
$user  = $env:TF_SSH_USER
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
    if ! grep -Eq '^Include[[:space:]]+/etc/ssh/sshd_config.d/\*\.conf' /etc/ssh/sshd_config; then
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi
    install -d -m 0755 /etc/ssh/sshd_config.d
    printf 'PermitRootLogin prohibit-password\nPubkeyAuthentication yes\n' > /etc/ssh/sshd_config.d/00-dr-db-terraform.conf
else
    printf '%s ALL=(root) NOPASSWD: ALL\n' "$user" > /etc/sudoers.d/90-dr-db-terraform
    chmod 0440 /etc/sudoers.d/90-dr-db-terraform
    visudo -cf /etc/sudoers.d/90-dr-db-terraform >/dev/null
fi
/usr/sbin/sshd -t
systemctl enable --now sshd
systemctl reload sshd
'@
$bootstrap = $bootstrap.Replace('__USER__',$user).Replace('__PUB64__',$pub64) -replace "`r",''
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bootstrap))
$guestCommand = "echo $encoded | base64 -d | /bin/bash"

$guestReady = $false
for ($i = 0; $i -lt 24; $i++) {
    if (Invoke-Probe -Exe $vmrun -Arguments @('-T','ws','-gu','root','-gp',$env:TF_GUEST_ROOT_PASSWORD,'runProgramInGuest',$target,'/bin/bash','-c',$guestCommand)) {
        $guestReady = $true
        break
    }
    Start-Sleep -Seconds 5
}
if (!$guestReady) {
    throw 'VMware guest bootstrap failed for Hotel-DR-DB. Check open-vm-tools, root password, and sshd.'
}

$opts = @(
    '-i',$key,
    '-o','BatchMode=yes',
    '-o','IdentitiesOnly=yes',
    '-o','ConnectTimeout=5',
    '-o','StrictHostKeyChecking=accept-new',
    '-o',('UserKnownHostsFile="' + ($known -replace '\\','/') + '"'),
    '-o','HostKeyAlias=hotel-dr-db-local',
    '-o','LogLevel=ERROR'
)

$ready = $false
$ip = ''
for ($i = 0; $i -lt 90; $i++) {
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $ip = (& $vmrun -T ws getGuestIPAddress $target 2>$null | Select-Object -Last 1)
        $ipExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }

    if ($ipExit -eq 0 -and $ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
        $remote = "$user@$ip"
        if (Invoke-Probe -Exe $ssh -Arguments ($opts + @($remote,'sudo -n true'))) {
            $ready = $true
            break
        }
    }
    Start-Sleep -Seconds 5
}
if (!$ready) {
    throw 'Hotel-DR-DB guest SSH/sudo not ready after automatic bootstrap.'
}

# 2. Fetch verified Bastion host key over AWS SSM
$bastionHostKey = Get-BastionHostKeyViaSsm -AwsExe $awsExe -Region $env:TF_AWS_REGION -InstanceId $env:TF_BASTION_ID
$knownHostsLine = "$($env:TF_BASTION_IP) $bastionHostKey"

# 3. Validate DR private key and Terraform secret payload
$drKeyPath = $env:TF_DR_SSH_KEY
if (!(Test-Path -LiteralPath $drKeyPath -PathType Leaf)) {
    throw "DR SSH private key missing: $drKeyPath"
}
$drKeyContent = ([IO.File]::ReadAllText($drKeyPath) -replace "`r", '').TrimEnd("`n") + "`n"

$tfPayloadB64 = $env:TF_DR_PAYLOAD
if ([string]::IsNullOrWhiteSpace($tfPayloadB64)) { throw 'DR payload is empty.' }
$tfPayloadObj = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($tfPayloadB64)) | ConvertFrom-Json

# 4. Pack Ansible directory cleanly & normalize dr-setup.sh to LF before SCP
$ErrorActionPreference = 'Continue'
$stageLocal   = Join-Path ([IO.Path]::GetTempPath()) ('dr-ansible-' + [guid]::NewGuid().ToString('N'))
$ansibleZip   = $stageLocal + '.zip'
$tmpSetupSh   = $stageLocal + '-setup.sh'
$tmpStdinFile = $stageLocal + '-stdin.txt'
$tmpStdout    = $stageLocal + '-stdout.txt'
$tmpStderr    = $stageLocal + '-stderr.txt'
$remoteDir = (& $ssh @opts $remote 'umask 077; mktemp -d /tmp/dr-tf.XXXXXXXX')
if ($LASTEXITCODE -ne 0 -or $remoteDir -notmatch '^/tmp/dr-tf\.[a-zA-Z0-9]+$') {
    throw 'Cannot create guest staging directory on Hotel-DR-DB.'
}

try {
    $ansibleSrc = Join-Path $env:TF_SCRIPT_DIR 'ansible'
    if (!(Test-Path -LiteralPath (Join-Path $ansibleSrc 'site.yml') -PathType Leaf)) {
        throw "Ansible playbook not found: $ansibleSrc\site.yml"
    }
    New-Item -ItemType Directory -Path $stageLocal | Out-Null
    Copy-Item -Path (Join-Path $ansibleSrc '*') -Destination $stageLocal -Recurse -Force
    foreach ($exclude in @('credentials.json','generated.json')) {
        $p = Join-Path $stageLocal $exclude
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    }
    Compress-Archive -Path (Join-Path $stageLocal '*') -DestinationPath $ansibleZip -Force

    # Guarantee LF-only dr-setup.sh regardless of Git autocrlf settings on Windows
    $setupText = [IO.File]::ReadAllText((Join-Path $env:TF_SCRIPT_DIR 'dr-setup.sh')) -replace "`r", ''
    [IO.File]::WriteAllText($tmpSetupSh, $setupText, ([System.Text.UTF8Encoding]::new($false)))

    & $scp @opts $tmpSetupSh "${remote}:$remoteDir/dr-setup.sh"
    if ($LASTEXITCODE -ne 0) { throw 'dr-setup.sh transfer failed.' }
    & $scp @opts $ansibleZip "${remote}:$remoteDir/ansible.zip"
    if ($LASTEXITCODE -ne 0) { throw 'ansible.zip transfer failed.' }

    # Verify SHA256 integrity of staged files before sending secrets
    foreach ($entry in @(
        @{ Local = $tmpSetupSh; Remote = 'dr-setup.sh' },
        @{ Local = $ansibleZip; Remote = 'ansible.zip' }
    )) {
        $expected = (Get-FileHash -Algorithm SHA256 -LiteralPath $entry.Local).Hash.ToLowerInvariant()
        $hashOutput = @(& $ssh @opts $remote "sha256sum $remoteDir/$($entry.Remote)")
        if ($LASTEXITCODE -ne 0 -or $hashOutput.Count -ne 1 -or (($hashOutput[0] -split '\s+')[0] -ne $expected)) {
            throw "Staged file checksum mismatch: $($entry.Remote)"
        }
    }

    # Build combined secret payload and write strictly as BOM-free ASCII/UTF-8 bytes
    $combinedPayload = @{
        rds_admin_password = $tfPayloadObj.rds_admin_password
        repl_password      = $tfPayloadObj.repl_password
        dr_ssh_private_key = $drKeyContent
        known_hosts        = ($knownHostsLine + "`n")
        generated          = @{
            enabled                = $true
            bastion_ip             = $env:TF_BASTION_IP
            bastion_id             = $env:TF_BASTION_ID
            rds_host               = $env:TF_RDS_HOST
            rds_id                 = $env:TF_RDS_ID
            db_name                = $env:TF_DB_NAME
            db_user                = $env:TF_DB_USER
            asg_name               = $env:TF_ASG_NAME
            ssh_private_key        = "$remoteDir/id_ed25519"
            known_hosts_path       = "$remoteDir/known_hosts"
            dedicated_host_confirm = 'DEDICATED-HOTEL-DR'
        }
    }
    $combinedB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($combinedPayload | ConvertTo-Json -Depth 6 -Compress)))
    [IO.File]::WriteAllBytes($tmpStdinFile, [System.Text.Encoding]::ASCII.GetBytes($combinedB64 + "`n"))

    Write-Host "[DR] Running Ansible MariaDB 11.8 replication & backup setup on Hotel-DR-DB ($ip)..."
    $sshArgList = @(
        '-i', $key,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'ConnectTimeout=5',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', ('UserKnownHostsFile=' + ($known -replace '\\','/')),
        '-o', 'HostKeyAlias=hotel-dr-db-local',
        '-o', 'LogLevel=ERROR',
        $remote,
        "sudo -n bash $remoteDir/dr-setup.sh $remoteDir"
    )
    $proc = Start-Process -FilePath $ssh `
        -ArgumentList $sshArgList `
        -RedirectStandardInput $tmpStdinFile `
        -RedirectStandardOutput $tmpStdout `
        -RedirectStandardError $tmpStderr `
        -Wait -PassThru -NoNewWindow
    $setupExit = $proc.ExitCode
    $setupOutput = @()
    if (Test-Path -LiteralPath $tmpStdout) { $setupOutput += @(Get-Content -LiteralPath $tmpStdout -Encoding UTF8) }
    if (Test-Path -LiteralPath $tmpStderr) { $setupOutput += @(Get-Content -LiteralPath $tmpStderr -Encoding UTF8) }

    Remove-Variable combinedB64, combinedPayload, tfPayloadObj, drKeyContent -ErrorAction SilentlyContinue

    foreach ($line in $setupOutput) {
        if ($line -and $line -notmatch 'password|secret|BEGIN OPENSSH PRIVATE KEY') {
            Write-Host "  [guest] $line"
        }
    }
    if ($setupExit -ne 0 -or $setupOutput -notcontains 'DR_DB_SETUP_OK') {
        throw 'DR DB Ansible setup failed or completion marker missing. Check /var/log/hotel-dr-setup.log on Hotel-DR-DB.'
    }

    # Independent post-setup verification
    $verifyOutput = @(& $ssh @opts $remote "sudo -n /usr/local/sbin/hotel-dr-db verify")
    if ($LASTEXITCODE -ne 0) {
        throw "DR DB post-setup verification failed: $($verifyOutput -join ' ')"
    }
    foreach ($vLine in $verifyOutput) { Write-Host "  [verify] $vLine" }
    Write-Host "DR DB VM IP: $ip (MariaDB 11.8 Replica & Hourly Backup Active)"
} catch {
    Write-Error -Message "DR DB configure failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
} finally {
    Remove-Item -LiteralPath $tmpStdinFile, $tmpStdout, $tmpStderr, $tmpSetupSh, $ansibleZip -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $stageLocal -Recurse -Force -ErrorAction SilentlyContinue
    & $ssh @opts $remote "rm -rf $remoteDir" | Out-Null
}

exit 0
