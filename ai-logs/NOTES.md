# AI Coding Session Notes

## How AI Helped
- **Infrastructure & Nomad Jobspecs**: Scaffolded the AWS VPC/EC2/S3/IAM Terraform (`terraform/infra/`), Terraform Nomad/Consul provider deployment (`terraform/jobs/`), and `.nomad.hcl` jobs for Patroni + Postgres 17, the Heartbeat Writer, and periodic `pgBackRest` backups.
- **Automation & AI Harness**: Generated the one-command lifecycle/restore drill scripts (`scripts/`) and the Python AI ops harness (`harness/cli.py`, `harness/tools.py`) with read-only diagnostic tools and a code-enforced action allowlist.
- **Documentation**: Drafted `README.md`, `RUNBOOK.md`, and `RESULTS.md` templates.

## Where I Overrode / Fixed AI's Output During Live Testing
1. **Nomad Variable ACL Scoping (`403 Permission denied`)**: AI initially placed all secrets under `nomad/jobs/patroni-postgres`, which blocked `heartbeat-writer` and `pgbackrest-backup` from reading them. Split into job-scoped Nomad Variables (`nomad/jobs/patroni-postgres`, `nomad/jobs/heartbeat-writer`, `nomad/jobs/pgbackrest-backup`).
2. **Nomad Docker `:latest` Pull & Image GC**: AI tagged the heartbeat image `:latest`, which Nomad's Docker driver tries to pull from Docker Hub even with `force_pull = false`, and Nomad's image GC removed local images after failed tasks. Switched `heartbeat-writer` to use local `gocredit-patroni:17`, disabled `gc.image`, and added image checks in `up.ps1` and `restore-drill.ps1`.
3. **Container & Host Volume Permissions**: AI rendered `patroni.yml` with `0600` (owned by `root`), causing `PermissionError` for UID 999 (`postgres`), and `mkdir` left `pgdata` at `0755`. Changed template perms to `0644` and enforced `chmod 0700` on `pgdata`.
4. **PITR Restore Drill (`PGDATA`, Timelines & Leader Race)**:
   - `postgres:17-bookworm` entrypoint defaulted `PGDATA` to `/var/lib/postgresql/data` instead of `/var/lib/postgresql/data/pgdata`, causing `pitr-verify` to exit thinking the DB was uninitialized. Added `-e PGDATA=/var/lib/postgresql/data/pgdata` and `-c archive_mode=off`.
   - After multiple failovers bumped Postgres timelines, `pgbackrest restore` needed `--target-timeline=latest` and a pre-drop incremental backup with `stanza-upgrade`.
   - Re-deploying all 3 nodes simultaneously after restore caused a `system_id` `initdb` race; added `nomad node eligibility -disable/-enable` sequencing so `node-1` boots as Primary first.
5. **Windows PowerShell SSH & Quoting**: PowerShell 5.1 stripped double quotes and prepended a UTF-8 BOM when piping scripts to SSH, and `checkip.amazonaws.com` returned IPv6. Switched to `api.ipify.org`, piped scripts via `tr -d '\r'` + `sed` BOM stripping, and wrapped `ssh` stderr handling.
6. **AI Harness Connectivity & Allowlist**: Forced IPv4 sockets for Python `requests`/`httpx` on a broken-IPv6 network, added Groq provider support with automatic `429` TPM retry and extra-arg filtering, and listed exact `ALLOWED_ACTIONS` names in `propose_and_run_action`'s docstring.
