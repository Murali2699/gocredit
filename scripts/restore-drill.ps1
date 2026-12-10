<#
.SYNOPSIS
End-to-end PITR restore drill: creates a test table, simulates DROP TABLE, restores to point-in-time, starts Postgres, confirms heartbeat writes, and prints timings.
#>
$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$InfraDir = Join-Path $RootDir "terraform\infra"
$EnvFile = Join-Path $RootDir ".secrets\.env"
$KeyPath = Join-Path $RootDir ".secrets\aws-key.pem"

$EnvMap = @{}
Get-Content $EnvFile | ForEach-Object { if ($_ -match "^([^#=]+)=(.*)$") { $EnvMap[$matches[1].Trim()] = $matches[2].Trim() } }
$NomadToken = $EnvMap["NOMAD_TOKEN"]
$PublicIps = (terraform -chdir="$InfraDir" output -json node_public_ips | ConvertFrom-Json)
$Node1Ip = $PublicIps[0]

$RemoteCmd = @'
set -euo pipefail
export NOMAD_ADDR=http://127.0.0.1:4646
export NOMAD_TOKEN='__NOMAD_TOKEN__'

PRIMARY_NODE=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node')
ALLOC_ID=$(nomad job allocs -json patroni-postgres | jq -r --arg node "$PRIMARY_NODE" '.[] | select(.ClientStatus=="running" and .NodeName==$node) | .ID' | head -n1)

echo "=== 1. Creating critical_orders table (100 rows) ==="
nomad alloc exec "$ALLOC_ID" psql -U postgres -c "DROP TABLE IF EXISTS critical_orders; CREATE TABLE critical_orders (id INT PRIMARY KEY, note TEXT); INSERT INTO critical_orders SELECT g, 'order-' || g FROM generate_series(1, 100) g;"
nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main stanza-upgrade >/dev/null 2>&1 || true
if ! nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main --type=incr backup; then
  nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main --type=full backup
fi
TARGET_TIME=$(nomad alloc exec "$ALLOC_ID" psql -U postgres -tAc "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US+00');")
echo "Recorded PITR target timestamp: $TARGET_TIME"

sleep 3
echo "=== 2. Simulating accidental DROP TABLE ==="
nomad alloc exec "$ALLOC_ID" psql -U postgres -c "DROP TABLE critical_orders;"
nomad alloc exec "$ALLOC_ID" psql -U postgres -c "SELECT pg_switch_wal();"
sleep 8

echo "=== 3. Starting Restore Drill Timer ==="
T_START=$(date +%s)

echo "Stopping patroni-postgres job..."
nomad job stop -purge patroni-postgres >/dev/null || true
sleep 5

echo "Clearing old PGDATA on node-1 and restoring from S3 to $TARGET_TIME..."
sudo rm -rf /opt/nomad/volumes/pgdata/pgdata
sudo mkdir -p /opt/nomad/volumes/pgdata/pgdata
sudo chown -R 999:999 /opt/nomad/volumes/pgdata
sudo chmod 0700 /opt/nomad/volumes/pgdata/pgdata
if ! sudo docker image inspect gocredit-patroni:17 >/dev/null 2>&1; then
  sudo docker build -t gocredit-patroni:17 /opt/gocredit/docker/patroni >/dev/null
fi

S3_BUCKET=$(curl -sf "http://127.0.0.1:8500/v1/kv/gocredit/config/s3_bucket?raw")
AWS_REGION=$(curl -sf "http://127.0.0.1:8500/v1/kv/gocredit/config/aws_region?raw")
cat <<EOF >/tmp/restore-pgbackrest.conf
[global]
repo1-type=s3
repo1-s3-bucket=$S3_BUCKET
repo1-s3-endpoint=s3.$AWS_REGION.amazonaws.com
repo1-s3-region=$AWS_REGION
repo1-s3-key-type=auto
repo1-path=/pgbackrest
start-fast=y

[main]
pg1-path=/var/lib/postgresql/data/pgdata
EOF

sudo docker run --rm --network host \
  -v /opt/nomad/volumes/pgdata:/var/lib/postgresql/data \
  -v /tmp/restore-pgbackrest.conf:/tmp/pgbackrest.conf:ro \
  gocredit-patroni:17 \
  pgbackrest --config=/tmp/pgbackrest.conf --stanza=main \
  --type=time --target="$TARGET_TIME" --target-timeline=latest --target-action=promote --delta restore

T_RESTORE_DATA=$(date +%s)
echo "pgBackRest data restore finished in $((T_RESTORE_DATA - T_START))s"

echo "=== 4. Starting restored Postgres in recovery mode & promoting ==="
sudo docker rm -f pitr-verify >/dev/null 2>&1 || true
sudo docker run -d --name pitr-verify --network host \
  -e PGDATA=/var/lib/postgresql/data/pgdata \
  -v /opt/nomad/volumes/pgdata:/var/lib/postgresql/data \
  -v /tmp/restore-pgbackrest.conf:/tmp/pgbackrest.conf:ro \
  gocredit-patroni:17 \
  postgres -D /var/lib/postgresql/data/pgdata -c listen_addresses='*' -c archive_mode=off

for i in $(seq 1 60); do
  RUNNING=$(sudo docker inspect -f '{{.State.Running}}' pitr-verify 2>/dev/null || echo "false")
  if [ "$RUNNING" != "true" ]; then
    echo "pitr-verify exited unexpectedly; logs:"
    sudo docker logs pitr-verify 2>&1 | tail -n 30
    exit 1
  fi
  if sudo docker exec pitr-verify pg_isready -U postgres >/dev/null 2>&1; then
    IN_REC=$(sudo docker exec pitr-verify psql -U postgres -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "t")
    if [ "$IN_REC" = "f" ]; then
      break
    fi
  fi
  sleep 2
done

RECOVERED_COUNT=$(sudo docker exec pitr-verify psql -U postgres -tAc "SELECT count(*) FROM critical_orders;")
echo "Recovered critical_orders row count: $RECOVERED_COUNT (expected 100)"
sudo docker exec pitr-verify psql -U postgres -c "SELECT * FROM critical_orders ORDER BY id LIMIT 5;"
sudo docker stop pitr-verify >/dev/null && sudo docker rm pitr-verify >/dev/null

echo "Cleaning recovery settings from restored PGDATA so Patroni promotes node-1 cleanly..."
sudo rm -f /opt/nomad/volumes/pgdata/pgdata/standby.signal /opt/nomad/volumes/pgdata/pgdata/recovery.signal
sudo sed -i '/restore_command\|recovery_target/d' /opt/nomad/volumes/pgdata/pgdata/postgresql.auto.conf 2>/dev/null || true

echo "Clearing old Consul Patroni DCS key so node-1 bootstraps cluster with restored data..."
curl -sf -X DELETE "http://127.0.0.1:8500/v1/kv/service/postgres-patroni?recurse=true" >/dev/null || true
echo "RESTORE_START_TS=$T_START"
'@.Replace('__NOMAD_TOKEN__', $NomadToken)

$DrillTimer = [System.Diagnostics.Stopwatch]::StartNew()
$ErrorActionPreference = "Continue"
$RemoteCmd | ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "cat > /tmp/gocredit_step.sh && tr -d '\r' < /tmp/gocredit_step.sh | sed '1s/^\xef\xbb\xbf//' > /tmp/gocredit_run.sh && bash /tmp/gocredit_run.sh"
$rc = $LASTEXITCODE
$ErrorActionPreference = "Stop"
if ($rc -ne 0) { throw "Remote restore step failed with exit code $rc" }

Write-Host "Clearing stale pgdata on replica nodes so they re-sync from restored primary..." -ForegroundColor Cyan
for ($idx = 1; $idx -lt $PublicIps.Count; $idx++) {
    $rip = $PublicIps[$idx]
    $ErrorActionPreference = "Continue"
    ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$rip" "sudo rm -rf /opt/nomad/volumes/pgdata/pgdata && sudo mkdir -p /opt/nomad/volumes/pgdata/pgdata && sudo chown -R 999:999 /opt/nomad/volumes/pgdata && sudo chmod 0700 /opt/nomad/volumes/pgdata/pgdata; if ! sudo docker image inspect gocredit-patroni:17 >/dev/null 2>&1; then sudo docker build -t gocredit-patroni:17 /opt/gocredit/docker/patroni >/dev/null; fi"
    $ErrorActionPreference = "Stop"
}

Write-Host "Temporarily disabling placement on replica nodes so node-1 bootstraps as primary first..." -ForegroundColor Cyan
$PreCmd = @'
export NOMAD_ADDR=http://127.0.0.1:4646
export NOMAD_TOKEN='__TOK__'
for n in node-2 node-3; do
  NID=$(nomad node status -json | jq -r --arg name "$n" '.[] | select(.Name==$name) | .ID')
  if [ -n "$NID" ]; then nomad node eligibility -disable "$NID" >/dev/null; fi
done
'@.Replace('__TOK__', $NomadToken)
$ErrorActionPreference = "Continue"
$PreCmd | ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "cat > /tmp/gocredit_step.sh && tr -d '\r' < /tmp/gocredit_step.sh | sed '1s/^\xef\xbb\xbf//' > /tmp/gocredit_run.sh && bash /tmp/gocredit_run.sh"
$ErrorActionPreference = "Stop"

Write-Host "Re-deploying patroni-postgres job via Terraform and confirming heartbeat writes..." -ForegroundColor Cyan
$JobsDir = Join-Path $RootDir "terraform\jobs"
$AwsRegion = terraform -chdir="$InfraDir" output -raw aws_region
terraform -chdir="$JobsDir" apply -auto-approve `
    -var="nomad_addr=$($EnvMap['NOMAD_ADDR'])" `
    -var="nomad_token=$NomadToken" `
    -var="consul_addr=$($EnvMap['CONSUL_ADDR'])" `
    -var="s3_bucket=$($EnvMap['S3_BUCKET'])" `
    -var="aws_region=$AwsRegion"

$ConfirmCmd = @'
export NOMAD_ADDR=http://127.0.0.1:4646
export NOMAD_TOKEN='__TOK__'
for i in $(seq 1 40); do
  PRIMARY=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node // empty')
  if [ -n "$PRIMARY" ]; then
    echo "Restored cluster primary online: $PRIMARY"
    break
  fi
  sleep 3
done
for n in node-2 node-3; do
  NID=$(nomad node status -json | jq -r --arg name "$n" '.[] | select(.Name==$name) | .ID')
  if [ -n "$NID" ]; then nomad node eligibility -enable "$NID" >/dev/null; fi
done
nomad job eval patroni-postgres >/dev/null
echo "Waiting for replicas to join and stream..."
for i in $(seq 1 40); do
  COUNT=$(curl -sf "http://10.0.1.83:8008/cluster" 2>/dev/null | jq '[.members[] | select(.state=="running" or .state=="streaming")] | length' 2>/dev/null || echo 0)
  if [ "$COUNT" -eq 3 ]; then
    echo "All 3 Patroni nodes are running/streaming!"
    break
  fi
  sleep 3
done
sleep 5
HB_ALLOC=$(nomad job allocs -json heartbeat-writer | jq -r '.[] | select(.ClientStatus=="running") | .ID' | head -n1)
echo "Heartbeat writer confirmation:"
nomad alloc logs "$HB_ALLOC" | tail -n 10
'@.Replace('__TOK__', $NomadToken)

$ErrorActionPreference = "Continue"
$ConfirmCmd | ssh -i $KeyPath -o StrictHostKeyChecking=no -o LogLevel=ERROR "ubuntu@$Node1Ip" "cat > /tmp/gocredit_step.sh && tr -d '\r' < /tmp/gocredit_step.sh | sed '1s/^\xef\xbb\xbf//' > /tmp/gocredit_run.sh && bash /tmp/gocredit_run.sh"
$DrillTimer.Stop()
Write-Host ("Total Restore Drill Wall-Clock Time: {0:N1}s" -f $DrillTimer.Elapsed.TotalSeconds) -ForegroundColor Green
