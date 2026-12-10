job "pgbackrest-backup" {
  datacenters = ["dc1"]
  type        = "batch"

  periodic {
    cron             = "0 * * * *"
    prohibit_overlap = true
    time_zone        = "UTC"
  }

  group "backup" {
    count = 1

    network {
      mode = "host"
    }

    task "run-backup" {
      driver = "raw_exec"

      config {
        command = "/bin/bash"
        args    = ["/local/run_backup.sh"]
      }

      template {
        destination = "local/run_backup.sh"
        perms       = "0755"
        data        = <<-EOF
          #!/usr/bin/env bash
          set -euo pipefail

          {{- with nomadVar "nomad/jobs/pgbackrest-backup" }}
          export NOMAD_TOKEN="{{ .nomad_token }}"
          {{- end }}
          export NOMAD_ADDR="http://127.0.0.1:4646"

          # Find which Consul node currently holds the Patroni primary
          PRIMARY_NODE=$(curl -sf "http://127.0.0.1:8500/v1/catalog/service/postgres-patroni?tag=master" | jq -r '.[0].Node')
          if [ -z "$PRIMARY_NODE" ] || [ "$PRIMARY_NODE" = "null" ]; then
            echo "ERROR: Could not find Patroni primary in Consul"
            exit 1
          fi

          # Find the running patroni-postgres allocation on that primary node
          ALLOC_ID=$(nomad job allocs -json patroni-postgres | jq -r --arg node "$PRIMARY_NODE" '.[] | select(.ClientStatus=="running" and .NodeName==$node) | .ID' | head -n1)
          if [ -z "$ALLOC_ID" ]; then
            echo "ERROR: Could not find running Nomad allocation on $PRIMARY_NODE"
            exit 1
          fi

          echo "Running pgBackRest incremental backup on primary node=$PRIMARY_NODE alloc=$ALLOC_ID"
          nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main stanza-create
          nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main --type=incr backup
          nomad alloc exec "$ALLOC_ID" pgbackrest --config=/local/pgbackrest.conf --stanza=main info
        EOF
      }

      resources {
        cpu    = 200
        memory = 128
      }
    }
  }
}
