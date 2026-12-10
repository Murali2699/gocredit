job "patroni-postgres" {
  datacenters = ["dc1"]
  type        = "service"

  constraint {
    operator = "distinct_hosts"
    value    = "true"
  }

  group "postgres" {
    count = 3

    network {
      mode = "host"
      port "pg" {
        static = 5432
      }
      port "patroni" {
        static = 8008
      }
    }

    volume "pgdata" {
      type      = "host"
      read_only = false
      source    = "pgdata"
    }

    service {
      name = "patroni-api"
      port = "patroni"

      check {
        type     = "http"
        path     = "/health"
        interval = "5s"
        timeout  = "2s"
      }
    }

    task "patroni" {
      driver = "docker"

      config {
        image        = "gocredit-patroni:17"
        force_pull   = false
        network_mode = "host"
        command      = "patroni"
        args         = ["/local/patroni.yml"]
      }

      volume_mount {
        volume      = "pgdata"
        destination = "/var/lib/postgresql/data"
        read_only   = false
      }

      template {
        destination = "local/pgbackrest.conf"
        perms       = "0644"
        data        = <<-EOF
          {{- with nomadVar "nomad/jobs/patroni-postgres" }}
          [global]
          repo1-type=s3
          repo1-s3-bucket={{ .s3_bucket }}
          repo1-s3-endpoint=s3.{{ .aws_region }}.amazonaws.com
          repo1-s3-region={{ .aws_region }}
          repo1-s3-key-type=auto
          repo1-path=/pgbackrest
          repo1-retention-full=2
          start-fast=y
          log-level-console=info
          log-path=/var/log/pgbackrest

          [main]
          pg1-path=/var/lib/postgresql/data/pgdata
          {{- end }}
        EOF
      }

      template {
        destination = "local/patroni.yml"
        perms       = "0644"
        data        = <<-EOF
          {{- with nomadVar "nomad/jobs/patroni-postgres" }}
          scope: postgres-patroni
          namespace: /service/
          name: {{ env "node.unique.name" }}

          restapi:
            listen: 0.0.0.0:8008
            connect_address: {{ env "attr.unique.network.ip-address" }}:8008

          consul:
            host: 127.0.0.1:8500
            register_service: true

          bootstrap:
            dcs:
              ttl: 15
              loop_wait: 5
              retry_timeout: 5
              maximum_lag_on_failover: 1048576
              postgresql:
                use_pg_rewind: true
                use_slots: true
                parameters:
                  wal_level: replica
                  hot_standby: "on"
                  max_wal_senders: 10
                  max_replication_slots: 10
                  wal_log_hints: "on"
                  archive_mode: "on"
                  archive_command: "pgbackrest --config=/local/pgbackrest.conf --stanza=main archive-push %p"
                  archive_timeout: 60

            initdb:
              - encoding: UTF8
              - data-checksums

            pg_hba:
              - host replication replicator 10.0.0.0/16 scram-sha-256
              - host all all 10.0.0.0/16 scram-sha-256
              - host all all 127.0.0.1/32 scram-sha-256

          postgresql:
            listen: 0.0.0.0:5432
            connect_address: {{ env "attr.unique.network.ip-address" }}:5432
            data_dir: /var/lib/postgresql/data/pgdata
            bin_dir: /usr/lib/postgresql/17/bin
            authentication:
              replication:
                username: replicator
                password: {{ .pg_replication_pass }}
              superuser:
                username: postgres
                password: {{ .pg_superuser_pass }}
            parameters:
              unix_socket_directories: '/var/run/postgresql'
              shared_buffers: '512MB'

          tags:
            nofailover: false
            noloadbalance: false
            clonefrom: false
            nosync: false
          {{- end }}
        EOF
      }

      resources {
        cpu    = 1000
        memory = 2048
      }
    }
  }
}
