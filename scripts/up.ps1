<#
.SYNOPSIS
One-command bring-up: provisions AWS VPC/S3/EC2, bootstraps Nomad ACLs, and deploys Nomad jobs via Terraform.
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$InfraDir = Join-Path $RootDir "terraform\infra"
$JobsDir = Join-Path $RootDir "terraform\jobs"
$SecretsDir = Join-Path $RootDir ".secrets"
$EnvFile = Join-Path $SecretsDir ".env"
$KeyPath = Join-Path $SecretsDir "aws-key.pem"

if (-not (Test-Path $SecretsDir)) { New-Item -ItemType Directory -Path $SecretsDir | Out-Null }

# Detect current public IPv4 for Security Group restriction
try {
    $MyIp = (Invoke-RestMethod -Uri "https://api.ipify.org" -TimeoutSec 5).Trim()
    if ($MyIp -match "^\d+\.\d+\.\d+\.\d+$") { $AllowedCidr = "$MyIp/32" } else { $AllowedCidr = "0.0.0.0/0" }
} catch {
    $AllowedCidr = "0.0.0.0/0"
}
Write-Host "Using allowed_cidr = $AllowedCidr" -ForegroundColor Cyan

# 1. Provision AWS infra + 3 Nomad/Consul EC2s
$InfraTimer = [System.Diagnostics.Stopwatch]::StartNew()
terraform -chdir="$InfraDir" init
terraform -chdir="$InfraDir" apply -auto-approve -var="allowed_cidr=$AllowedCidr"
$InfraTimer.Stop()
Write-Host ("Infra terraform apply finished in {0:N1}s" -f $InfraTimer.Elapsed.TotalSeconds) -ForegroundColor Green

$PublicIps = (terraform -chdir="$InfraDir" output -json node_public_ips | ConvertFrom-Json)
$NomadAddr = terraform -chdir="$InfraDir" output -raw nomad_addr
$ConsulAddr = terraform -chdir="$InfraDir" output -raw consul_addr
$S3Bucket = terraform -chdir="$InfraDir" output -raw s3_bucket
$AwsRegion = terraform -chdir="$InfraDir" output -raw aws_region
$Node1Ip = $PublicIps[0]

# Fix Windows NTFS permissions on .pem key so OpenSSH accepts it
icacls $KeyPath /inheritance:r | Out-Null
icacls $KeyPath /grant:r "$($env:USERNAME):(R)" | Out-Null

# 2. Wait for cloud-init user-data to complete on all 3 nodes
Write-Host "Waiting for Nomad, Consul, and Docker images to finish installing on all 3 nodes..." -ForegroundColor Cyan
foreach ($ip in $PublicIps) {
    $ready = $false
    Write-Host -NoNewline "  Checking $ip"
    for ($i = 0; $i -lt 60; $i++) {
        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $res = ssh -i $KeyPath -o BatchMode=yes -o StrictHostKeyChecking=no -o LogLevel=ERROR -o ConnectTimeout=5 "ubuntu@$ip" "test -f /var/log/user-data-done && echo READY" 2>$null
        $ErrorActionPreference = $prevPref
        if ($res -eq "READY") {
            Write-Host " -> READY" -ForegroundColor Green
            $prevPref2 = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            ssh -i $KeyPath -o BatchMode=yes -o StrictHostKeyChecking=no -o LogLevel=ERROR -o ConnectTimeout=5 "ubuntu@$ip" "if ! sudo docker image inspect gocredit-patroni:17 >/dev/null 2>&1; then sudo docker build -t gocredit-patroni:17 /opt/gocredit/docker/patroni >/dev/null; fi; if ! sudo docker image inspect gocredit-heartbeat:latest >/dev/null 2>&1; then sudo docker build -t gocredit-heartbeat:latest /opt/gocredit/docker/heartbeat >/dev/null; fi" 2>$null
            $ErrorActionPreference = $prevPref2
            $ready = $true
            break
        }
        Write-Host -NoNewline "."
        Start-Sleep -Seconds 10
    }
    if (-not $ready) { throw "Timed out waiting for bootstrap on $ip" }
}

# 3. Wait for Consul & Nomad leaders, then bootstrap Nomad ACL
Write-Host "Waiting for Consul & Nomad leader election..." -ForegroundColor Cyan
for ($i = 0; $i -lt 30; $i++) {
    try {
        $leader = (Invoke-RestMethod -Uri "$ConsulAddr/v1/status/leader" -TimeoutSec 3)
        if ($leader) { break }
    } catch {}
    Start-Sleep -Seconds 3
}

$prevPref = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$BootstrapOut = ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "nomad acl bootstrap -json 2>&1"
$ErrorActionPreference = $prevPref
$NomadToken = $null
try {
    $Parsed = $BootstrapOut | ConvertFrom-Json
    $NomadToken = $Parsed.SecretID
} catch {
    Write-Host "Nomad ACLs may already be bootstrapped; checking .secrets\.env for existing NOMAD_TOKEN..." -ForegroundColor Yellow
}

# Update .secrets/.env while preserving GEMINI_API_KEY
$EnvMap = @{}
if (Test-Path $EnvFile) {
    Get-Content $EnvFile | ForEach-Object {
        if ($_ -match "^([^#=]+)=(.*)$") { $EnvMap[$matches[1].Trim()] = $matches[2].Trim() }
    }
} elseif (Test-Path (Join-Path $SecretsDir ".env.example")) {
    Get-Content (Join-Path $SecretsDir ".env.example") | ForEach-Object {
        if ($_ -match "^([^#=]+)=(.*)$") { $EnvMap[$matches[1].Trim()] = $matches[2].Trim() }
    }
}

if ($NomadToken) { $EnvMap["NOMAD_TOKEN"] = $NomadToken }
else { $NomadToken = $EnvMap["NOMAD_TOKEN"] }

$EnvMap["NOMAD_ADDR"] = $NomadAddr
$EnvMap["CONSUL_ADDR"] = $ConsulAddr
$EnvMap["S3_BUCKET"] = $S3Bucket

$EnvLines = $EnvMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
$EnvLines | Set-Content -Path $EnvFile -Encoding UTF8

# 4. Deploy Consul KV, Nomad Variables, and Nomad Jobs via Terraform
Write-Host "Deploying Nomad jobs and Consul config via Terraform..." -ForegroundColor Cyan
terraform -chdir="$JobsDir" init
terraform -chdir="$JobsDir" apply -auto-approve `
    -var="nomad_addr=$NomadAddr" `
    -var="nomad_token=$NomadToken" `
    -var="consul_addr=$ConsulAddr" `
    -var="s3_bucket=$S3Bucket" `
    -var="aws_region=$AwsRegion"

Write-Host "`nCluster is UP!" -ForegroundColor Green
Write-Host "  Nomad UI : $NomadAddr"
Write-Host "  Consul UI: $ConsulAddr"
Write-Host "  S3 Bucket: $S3Bucket"
Write-Host "  SSH Node1: ssh -i .secrets\aws-key.pem ubuntu@$Node1Ip"
