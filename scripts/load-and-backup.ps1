<#
.SYNOPSIS
Loads ~5 GB pgbench data (scale 350), creates pgBackRest stanza, runs full + incremental backups, and prints timings.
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

PRIMARY_NODE=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node')
ALLOC_ID=$(nomad job allocs -json patroni-postgres | jq -r --arg node "$PRIMARY_NODE" '.[] | select(.ClientStatus=="running" and .NodeName==$node) | .ID' | head -n1)
echo "Primary node: $PRIMARY_NODE (alloc: $ALLOC_ID)"

echo "=== 1. Creating pgBackRest stanza ==="
nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main stanza-create

echo "=== 2. Loading ~5 GB pgbench data (scale 350) ==="
START_LOAD=$(date +%s)
nomad alloc exec "$ALLOC_ID" pgbench -U postgres -i -s 350 postgres
END_LOAD=$(date +%s)
echo "pgbench load took $((END_LOAD - START_LOAD))s"

echo "=== 3. Running FULL backup ==="
START_FULL=$(date +%s)
nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main --type=full backup
END_FULL=$(date +%s)
echo "Full backup took $((END_FULL - START_FULL))s"

echo "=== 4. Generating write traffic & running INCREMENTAL backup ==="
nomad alloc exec "$ALLOC_ID" pgbench -U postgres -c 4 -T 20 postgres
START_INCR=$(date +%s)
nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main --type=incr backup
END_INCR=$(date +%s)
echo "Incremental backup took $((END_INCR - START_INCR))s"

echo "=== 5. Backup summary ==="
nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main info
'@.Replace('__NOMAD_TOKEN__', $NomadToken)

$ErrorActionPreference = "Continue"
$RemoteCmd | ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "cat > /tmp/gocredit_step.sh && tr -d '\r' < /tmp/gocredit_step.sh | sed '1s/^\xef\xbb\xbf//' > /tmp/gocredit_run.sh && bash /tmp/gocredit_run.sh"
