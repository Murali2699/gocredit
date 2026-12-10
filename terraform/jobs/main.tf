resource "random_password" "pg_superuser" {
  length  = 24
  special = false
}

resource "random_password" "pg_replication" {
  length  = 24
  special = false
}

resource "consul_keys" "cluster_config" {
  key {
    path  = "gocredit/config/s3_bucket"
    value = var.s3_bucket
  }
  key {
    path  = "gocredit/config/aws_region"
    value = var.aws_region
  }
}

resource "nomad_variable" "patroni_secrets" {
  path = "nomad/jobs/patroni-postgres"

  items = {
    pg_superuser_pass   = random_password.pg_superuser.result
    pg_replication_pass = random_password.pg_replication.result
    s3_bucket           = var.s3_bucket
    aws_region          = var.aws_region
  }
}

resource "nomad_variable" "heartbeat_secrets" {
  path = "nomad/jobs/heartbeat-writer"

  items = {
    pg_superuser_pass = random_password.pg_superuser.result
  }
}

resource "nomad_variable" "backup_secrets" {
  path = "nomad/jobs/pgbackrest-backup"

  items = {
    nomad_token = var.nomad_token
  }
}

resource "nomad_job" "patroni" {
  jobspec = file("${path.module}/../../nomad/patroni.nomad.hcl")

  depends_on = [
    nomad_variable.patroni_secrets,
    consul_keys.cluster_config,
  ]
}

resource "nomad_job" "heartbeat" {
  jobspec = file("${path.module}/../../nomad/heartbeat.nomad.hcl")

  depends_on = [
    nomad_job.patroni,
    nomad_variable.heartbeat_secrets,
  ]
}

resource "nomad_job" "backup" {
  jobspec = file("${path.module}/../../nomad/backup.nomad.hcl")

  depends_on = [
    nomad_job.patroni,
    nomad_variable.backup_secrets,
  ]
}
