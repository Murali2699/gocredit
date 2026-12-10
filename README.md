# Self-Healing Postgres HA on Nomad + Consul + Patroni + AI Ops Harness

## Architecture Overview

This platform runs a 3-node self-healing PostgreSQL 17 cluster orchestrated by **HashiCorp Nomad** (with ACLs enabled) and **Consul** on AWS EC2 across 2 Availability Zones (`ap-south-2`):

```text
+-------------------------------------------------------------------+
|  AWS VPC (10.0.0.0/16, 2 AZs) + S3 Backup Bucket (IAM Instance)   |
|                                                                   |
|  [Node 1]                 [Node 2]                 [Node 3]       |
|  Nomad Server+Client      Nomad Server+Client      Nomad Srv+Cli  |
|  Consul Server+Client     Consul Server+Client     Consul Srv+Cli |
|  Patroni + Postgres 17    Patroni + Postgres 17    Patroni + PG17 |
|  Host Volume (/pgdata)    Host Volume (/pgdata)    Host Volume    |
+-------------------------------------------------------------------+
          |                              |
          | writes via Consul DNS        | WAL & backups (pgBackRest)
          v                              v
  [Heartbeat Writer]             [Amazon S3 Bucket]
  (1 row/sec, auto-reconnect)    (Full + Incr + continuous WAL)
```

- **Cluster & Service Discovery**: 3 EC2s (`t3.medium`) each run Nomad (server+client, ACLs on) and Consul (server+client). `systemd-resolved` forwards `.consul` DNS queries to `127.0.0.1:8600`, so applications connect to `master.postgres-patroni.service.consul:5432` without hardcoded IPs.
- **Patroni + Postgres 17**: Uses Consul as its DCS (no `etcd`). Health checks hit Patroni's REST API (`/health` on `:8008`).
- **Secrets**: Stored in **Nomad Variables** (`nomad/jobs/patroni-postgres`) via Terraform and rendered at runtime via `template` blocks. S3 access uses an EC2 IAM Instance Profile. No secrets exist in Git.
- **Backups & PITR**: `pgBackRest` streams continuous WAL segments to S3 and runs scheduled incremental backups via a Nomad `periodic` job.
- **AI Ops Harness**: A Python CLI (`harness/cli.py`) with read-only diagnostic tools and a code-enforced command allowlist + human `yes` approval gate.

## How to Run from Zero

### Prerequisites
- Terraform >= 1.5, AWS CLI configured (`aws configure`), Python >= 3.11, OpenSSH
- Copy `.secrets/.env.example` to `.secrets/.env` and set `GEMINI_API_KEY`.

### One-Command Bring-Up
```powershell
.\scripts\up.ps1
```

### Load ~5 GB Data & Run Backups
```powershell
.\scripts\load-and-backup.ps1
```

### Run Failover Test & Restore Drill
```powershell
.\scripts\failover-test.ps1
.\scripts\restore-drill.ps1
```

### Run AI Ops Harness
```powershell
pip install -r .\harness\requirements.txt
python .\harness\cli.py
```

### One-Command Teardown
```powershell
.\scripts\down.ps1
```

## Key Design Choices & Trade-Offs

1. **Nomad Host Volume (`host_volume "pgdata"`) vs Allocation Directory**:
   - *Choice*: Host volume at `/opt/nomad/volumes/pgdata`.
   - *Trade-off*: Allocation directories are ephemeral and deleted when allocations are rescheduled or GC'd. A host volume preserves `PGDATA` across container restarts and upgrades, while tying that node's copy of data to that EC2 instance (mitigated by Patroni replication across 3 nodes + S3 backups).
2. **Consul DNS (`master.postgres-patroni.service.consul`) vs HAProxy/PgBouncer**:
   - *Choice*: Direct Consul DNS with `systemd-resolved` forwarding.
   - *Trade-off*: Eliminates a proxy single point of failure and extra hop. Clients must reconnect on drop (demonstrated by the heartbeat writer) and respect short DNS TTLs.
3. **Host Network Mode for Patroni**:
   - *Choice*: `network { mode = "host" }` on ports `5432` and `8008`.
   - *Trade-off*: Avoids dynamic port mapping complexity for Postgres replication and Consul registration, at the cost of allowing only one Postgres instance per host.
4. **Code-Enforced Allowlist in AI Harness**:
   - *Choice*: Only read-only tools are exposed freely; `propose_and_run_action` validates against `ALLOWED_ACTIONS` regexes and requires typing `yes` on stdin.
   - *Trade-off*: Slightly less flexible than arbitrary shell execution, but prevents prompt injection or LLM hallucinations from mutating production state.

## Five Things to Change Before Production

1. **Separate Nomad/Consul Servers from Worker Clients**: Run 3 dedicated lightweight server nodes and separate Postgres client nodes so heavy database I/O or OOMs cannot destabilize Raft consensus.
2. **Enable mTLS + Gossip Encryption**: Enable TLS for Nomad HTTP/RPC/Serf, Consul RPC/HTTPS, and Patroni REST API/Postgres connections, plus Consul gossip encryption.
3. **Dedicated EBS Volumes for `PGDATA` & WAL**: Move `/opt/nomad/volumes/pgdata` off the OS root volume onto dedicated `gp3` (or `io2`) EBS volumes with provisioned IOPS and snapshots.
4. **Connection Pooler (PgBouncer) + VIP/NLB**: Place PgBouncer in front of Postgres and terminate connections cleanly during switchovers to minimize client error bursts.
5. **Remote Terraform State + Vault**: Store Terraform state in encrypted S3 + DynamoDB locking, and move database credentials from Nomad Variables into HashiCorp Vault with dynamic secrets rotation.
