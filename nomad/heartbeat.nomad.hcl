job "heartbeat-writer" {
  datacenters = ["dc1"]
  type        = "service"

  group "writer" {
    count = 1

    network {
      mode = "host"
    }

    task "heartbeat" {
      driver = "docker"

      config {
        image        = "gocredit-patroni:17"
        force_pull   = false
        network_mode = "host"
        command      = "python3"
        args         = ["-u", "/local/heartbeat.py"]
      }

      template {
        destination = "local/env.txt"
        env         = true
        data        = <<-EOF
          {{- with nomadVar "nomad/jobs/heartbeat-writer" }}
          PGHOST=master.postgres-patroni.service.consul
          PGPORT=5432
          PGUSER=postgres
          PGPASSWORD={{ .pg_superuser_pass }}
          PGDATABASE=postgres
          {{- end }}
        EOF
      }

      template {
        destination = "local/heartbeat.py"
        data        = <<-EOF
          import os
          import time
          from datetime import datetime, timezone
          import psycopg2

          DSN = (
              f"host={os.environ['PGHOST']} port={os.environ['PGPORT']} "
              f"dbname={os.environ['PGDATABASE']} user={os.environ['PGUSER']} "
              f"password={os.environ['PGPASSWORD']} connect_timeout=2"
          )

          def ensure_table(conn):
              with conn.cursor() as cur:
                  cur.execute(
                      """
                      CREATE TABLE IF NOT EXISTS heartbeat (
                          id BIGSERIAL PRIMARY KEY,
                          seq BIGINT NOT NULL,
                          client_ts TIMESTAMPTZ NOT NULL,
                          db_ts TIMESTAMPTZ NOT NULL DEFAULT now()
                      );
                      """
                  )
              conn.commit()

          def main():
              seq = 0
              conn = None
              while True:
                  seq += 1
                  now = datetime.now(timezone.utc)
                  try:
                      if conn is None or conn.closed != 0:
                          conn = psycopg2.connect(DSN)
                          conn.autocommit = False
                          ensure_table(conn)
                      with conn.cursor() as cur:
                          cur.execute(
                              "INSERT INTO heartbeat (seq, client_ts) VALUES (%s, %s) RETURNING inet_server_addr();",
                              (seq, now),
                          )
                          server_ip = cur.fetchone()[0]
                      conn.commit()
                      print(f"[OK]  seq={seq} ts={now.isoformat()} primary={server_ip}")
                  except Exception as exc:
                      print(f"[ERR] seq={seq} ts={now.isoformat()} error={exc}")
                      try:
                          if conn and not conn.closed:
                              conn.close()
                      except Exception:
                          pass
                      conn = None
                  time.sleep(1)

          if __name__ == "__main__":
              main()
        EOF
      }

      resources {
        cpu    = 200
        memory = 128
      }
    }
  }
}
