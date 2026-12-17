
[CmdletBinding()]
param(
    [string]$ConfigDir = 'C:\hotel-config'
)

$ErrorActionPreference = 'Stop'

function Invoke-Aws {
    param([string[]]$Arguments)

    $result = & aws @Arguments --no-cli-pager

    if ($LASTEXITCODE -ne 0) {
        throw "AWS CLI failed: $($Arguments[0]) $($Arguments[1])"
    }

    return $result
}

Write-Host '=== Terraform S3 Backend Setup ==='

# Read personal AWS configuration
$configPath = Join-Path $ConfigDir 'aws-config.json'
$config = Get-Content $configPath -Raw -Encoding UTF8 |
    ConvertFrom-Json

$region = $config.region

# Verify AWS account
$identity = Invoke-Aws @(
    'sts', 'get-caller-identity',
    '--output', 'json'
) | ConvertFrom-Json

$accountId = $identity.Account

if ($accountId -ne $config.account_id) {
    throw 'AWS account mismatch. Deployment stopped.'
}

Write-Host "[OK] AWS account: $accountId"

# Generate bucket name
$bucket = "hotel-terraform-state-$accountId"
$key = 'hotel/terraform.tfstate'

Write-Host "[INFO] Backend bucket: $bucket"

# Check existing bucket
$buckets = Invoke-Aws @(
    's3api', 'list-buckets',
    '--query', 'Buckets[].Name',
    '--output', 'json'
) | ConvertFrom-Json

if ($buckets -contains $bucket) {
    Write-Host '[OK] Existing bucket found.'
} else {
    Write-Host '[CREATE] Creating S3 bucket.'

    $createArgs = @(
        's3api', 'create-bucket',
        '--bucket', $bucket,
        '--region', $region
    )

    if ($region -ne 'us-east-1') {
        $createArgs += @(
            '--create-bucket-configuration',
            "LocationConstraint=$region"
        )
    }

    Invoke-Aws $createArgs | Out-Null
}

# Verify bucket ownership and region
Invoke-Aws @(
    's3api', 'head-bucket',
    '--bucket', $bucket,
    '--expected-bucket-owner', $accountId,
    '--region', $region
) | Out-Null

$location = Invoke-Aws @(
    's3api', 'get-bucket-location',
    '--bucket', $bucket,
    '--expected-bucket-owner', $accountId,
    '--output', 'json'
) | ConvertFrom-Json

$bucketRegion = $location.LocationConstraint

if (!$bucketRegion) {
    $bucketRegion = 'us-east-1'
}

if ($bucketRegion -ne $region) {
    throw 'S3 bucket region mismatch.'
}

# Block public access
Invoke-Aws @(
    's3api', 'put-public-access-block',
    '--bucket', $bucket,
    '--expected-bucket-owner', $accountId,
    '--public-access-block-configuration',
    'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
) | Out-Null

Write-Host '[OK] Public access blocked.'

# Enable versioning
Invoke-Aws @(
    's3api', 'put-bucket-versioning',
    '--bucket', $bucket,
    '--expected-bucket-owner', $accountId,
    '--versioning-configuration', 'Status=Enabled'
) | Out-Null

Write-Host '[OK] Versioning enabled.'

# Enable SSE-S3 encryption
Invoke-Aws @(
    's3api', 'put-bucket-encryption',
    '--bucket', $bucket,
    '--expected-bucket-owner', $accountId,
    '--server-side-encryption-configuration',
    'Rules=[{ApplyServerSideEncryptionByDefault={SSEAlgorithm=AES256}}]'
) | Out-Null

Write-Host '[OK] SSE-S3 encryption enabled.'

# Generate backend.hcl
$backendPath = Join-Path $ConfigDir 'backend.hcl'

@"
bucket = "$bucket"
key = "$key"
region = "$region"
encrypt = true
use_lockfile = true
allowed_account_ids = ["$accountId"]
"@ | Set-Content -LiteralPath $backendPath -Encoding ASCII

Write-Host "[OK] Backend configuration created: $backendPath"
Write-Host '=== S3 Backend Setup Complete ==='
