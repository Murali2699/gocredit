# Measured Results

> Fill in every value below with the exact numbers observed from running `up.ps1`, `load-and-backup.ps1`, `failover-test.ps1`, and `restore-drill.ps1`.

## 1. Infrastructure Provisioning
- **Fresh `terraform apply` (infra + cluster bootstrap)**: `<MEASURED_SECONDS>s`
- **Node spec**: 3 × `t3.medium` (Ubuntu 24.04, 30 GB `gp3`) across 2 AZs in `ap-south-2`

## 2. Failover Time & Heartbeat Loss (3 Runs)

| Run | Trigger Method | Old Primary -> New Primary (s) | Heartbeat Gap (s) | Lost Rows |
|---|---|---|---|---|
| Run 1 | `nomad alloc stop` on primary | `<MEASURED>s` | `<MEASURED>s` | `<MEASURED>` |
| Run 2 | `nomad alloc stop` on primary | `<MEASURED>s` | `<MEASURED>s` | `<MEASURED>` |
| Run 3 | EC2 reboot / stop on primary | `<MEASURED>s` | `<MEASURED>s` | `<MEASURED>` |

## 3. Backup Size & Duration (`pgbench -i -s 350`, ~5 GB)
- **Dataset size in Postgres**: `<MEASURED_GB> GB`
- **Full backup duration**: `<MEASURED>s` (S3 compressed size: `<MEASURED_MB> MB`)
- **Incremental backup duration**: `<MEASURED>s` (S3 size: `<MEASURED_MB> MB`)

## 4. Point-In-Time Recovery (PITR) Restore Drill (`DROP TABLE`)
- **Target timestamp (`TARGET_TIME`)**: `<YYYY-MM-DD HH:MM:SS UTC>`
- **Recovered table state**: `critical_orders` row count = `<MEASURED>/100`
- **Total restore time ("we decide to restore" -> "heartbeat writes succeed")**: `<MEASURED>s`
  - `pgBackRest` S3 download & restore: `<MEASURED>s`
  - Postgres WAL replay & promote + cluster rejoin: `<MEASURED>s`
  - **Note on scope**: Measured from `nomad job stop patroni-postgres` through `pgbackrest restore`, WAL recovery verification, and `heartbeat-writer` resuming `[OK]` inserts.
