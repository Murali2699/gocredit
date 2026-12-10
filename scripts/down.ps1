<#
.SYNOPSIS
One-command teardown: destroys all AWS resources (EC2s, VPC, S3 bucket, IAM, SG).
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$InfraDir = Join-Path $RootDir "terraform\infra"

Write-Host "Destroying all AWS infrastructure..." -ForegroundColor Yellow
terraform -chdir="$InfraDir" destroy -auto-approve -var="allowed_cidr=0.0.0.0/0"
Write-Host "Teardown complete. Verify in AWS Console if needed." -ForegroundColor Green
