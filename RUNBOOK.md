# Operations Runbook

## 1. Primary Node Dies
**Symptoms**: `heartbeat-writer` logs connection errors; Consul removes `master` tag from the dead node; Patroni elects a new primary within ~10–20s.

**Verify**:
1. Check Patroni cluster state:
   ```bash
   patronictl -c /local/patroni.yml list
   ```
2. Confirm Consul DNS points to the new primary:
   ```bash
   dig +short master.postgres-patroni.service.consul
   ```
3. Confirm `heartbeat-writer` resumed `[OK]` inserts:
   ```bash
   nomad job allocs heartbeat-writer
   nomad alloc logs <alloc_id> | tail -n 15
   ```

**Recovery**: If the dead EC2 instance returns, Nomad restarts the allocation and Patroni automatically re-joins it as a replica (using `pg_rewind` if timelines diverged).

---

## 2. Replica Dies or Lags Badly
**Symptoms**: `patronictl list` shows replica `stopped` or high `Lag in MB`; Prometheus/alert fires on replication lag.

**Diagnose**:
1. Check Nomad allocation events for OOM/crash:
   ```bash
   nomad job allocs patroni-postgres
   nomad alloc status <replica_alloc_id>
   ```
2. Inspect replica logs:
   ```bash
   nomad alloc logs -tail -n 50 <replica_alloc_id> patroni
   ```

**Fix**:
1. Restart the failed allocation:
   ```bash
   nomad alloc restart <replica_alloc_id>
   ```
2. If data directory is corrupted and `pg_rewind` cannot sync, Patroni's `reinit` can re-seed from the primary:
   ```bash
   nomad alloc exec <replica_alloc_id> patronictl -c /local/patroni.yml reinit postgres-patroni <node_name> --force
   ```

---

## 3. Full Restore from S3 Backup
**When**: Total cluster data loss or multi-node corruption.

**Steps**:
1. Run the automated restore script from the operator workstation:
   ```powershell
   .\scripts\restore-drill.ps1
   ```
2. Verify `pgBackRest` stanza health and latest backup:
   ```bash
   nomad alloc exec <primary_alloc_id> pgbackrest --config=/local/pgbackrest.conf --stanza=main info
   ```

---

## 4. Accidental `DROP TABLE` (Point-In-Time Recovery)
**When**: A destructive DDL/DML ran at a known approximate UTC time `T_bad`.

**Steps**:
1. Identify the exact recovery target timestamp `T_target` (a few seconds *before* `T_bad`).
2. Stop writes and stop `patroni-postgres`:
   ```bash
   nomad job stop -purge patroni-postgres
   ```
3. Clear `/opt/nomad/volumes/pgdata/pgdata` on the restore node and run `pgbackrest restore`:
   ```bash
   pgbackrest --config=/tmp/pgbackrest.conf --stanza=main \
     --type=time --target="<T_target>" --target-action=promote --delta restore
   ```
4. Start Postgres to replay WAL up to `T_target` and promote, verify the dropped table is back, clear Consul DCS key `/service/postgres-patroni` and stale replica `pgdata`, then re-deploy `patroni-postgres` via `terraform -chdir=terraform/jobs apply`.
