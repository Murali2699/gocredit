<#
.SYNOPSIS
Kills the current Patroni primary allocation while heartbeat-writer runs, then measures failover time and lost rows.
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$InfraDir = Join-Path $RootDir "terraform\infra"
$EnvFile = Join-Path $RootDir ".secrets\.env"
$KeyPath = Join-Path $RootDir ".secrets\aws-key.pem"

$EnvMap = @{}
Get-Content $EnvFile | ForEach-Object { if ($_ -match "^([^#=]+)=(.*)$") { $EnvMap[$matches[1].Trim()] = $matches[2].Trim() } }
$NomadToken = $EnvMap["NOMAD_TOKEN"]
$Node1Ip = (terraform -chdir="$InfraDir" output -json node_public_ips | ConvertFrom-Json)[0]

$RemoteCmd = @'
set -euo pipefail
export NOMAD_ADDR=http://127.0.0.1:4646
export NOMAD_TOKEN='__NOMAD_TOKEN__'

OLD_PRIMARY=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node')
OLD_ALLOC=$(nomad job allocs -json patroni-postgres | jq -r --arg node "$OLD_PRIMARY" '.[] | select(.ClientStatus=="running" and .NodeName==$node) | .ID' | head -n1)
echo "Current primary: $OLD_PRIMARY (alloc: $OLD_ALLOC)"

T0=$(date +%s)
echo "Stopping primary allocation $OLD_ALLOC at $(date -u +%H:%M:%S)..."
nomad alloc stop "$OLD_ALLOC" >/dev/null

while true; do
  NEW_PRIMARY=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node // empty')
  if [ -n "$NEW_PRIMARY" ] && [ "$NEW_PRIMARY" != "$OLD_PRIMARY" ]; then
    T1=$(date +%s)
    echo "New primary elected: $NEW_PRIMARY in $((T1 - T0))s"
    break
  fi
  sleep 1
done

sleep 5
echo "Recent heartbeat-writer logs:"
HB_ALLOC=$(nomad job allocs -json heartbeat-writer | jq -r '.[] | select(.ClientStatus=="running") | .ID' | head -n1)
nomad alloc logs "$HB_ALLOC" | tail -n 20
'@.Replace('__NOMAD_TOKEN__', $NomadToken)

$ErrorActionPreference = "Continue"
$RemoteCmd | ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "cat > /tmp/gocredit_step.sh && tr -d '\r' < /tmp/gocredit_step.sh | sed '1s/^\xef\xbb\xbf//' > /tmp/gocredit_run.sh && bash /tmp/gocredit_run.sh"
