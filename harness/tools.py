import json
import os
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path
import requests

ROOT_DIR = Path(__file__).resolve().parent.parent
KEY_PATH = ROOT_DIR / ".secrets" / "aws-key.pem"
AUDIT_LOG = ROOT_DIR / "harness" / "transcripts" / "audit.log"

# Strict code-enforced allowlist of mutating operations.
# Any action outside this dictionary is rejected in code regardless of LLM output.
ALLOWED_ACTIONS = {
    "restart_allocation": {
        "description": "Restart a specific Nomad allocation",
        "arg_pattern": r"^[a-f0-9-]{8,36}$",
        "cmd_template": "nomad alloc restart {target}",
    },
    "restart_job": {
        "description": "Restart a Nomad job",
        "arg_pattern": r"^(patroni-postgres|heartbeat-writer|pgbackrest-backup)$",
        "cmd_template": "nomad job restart {target}",
    },
    "force_backup": {
        "description": "Trigger an immediate run of the periodic pgBackRest backup job",
        "arg_pattern": r"^pgbackrest-backup$",
        "cmd_template": "nomad job periodic force {target}",
    },
}


def _nomad_headers() -> dict:
    return {"X-Nomad-Token": os.environ.get("NOMAD_TOKEN", "")}


def _nomad_addr() -> str:
    return os.environ["NOMAD_ADDR"].rstrip("/")


def _consul_addr() -> str:
    return os.environ["CONSUL_ADDR"].rstrip("/")


def _ssh_node1(cmd: str) -> str:
    host = _nomad_addr().replace("http://", "").split(":")[0]
    res = subprocess.run(
        [
            "ssh",
            "-i",
            str(KEY_PATH),
            "-o",
            "StrictHostKeyChecking=no",
            "-o",
            "ConnectTimeout=8",
            f"ubuntu@{host}",
            cmd,
        ],
        capture_output=True,
        text=True,
        timeout=30,
    )
    return (res.stdout + "\n" + res.stderr).strip()


def _log_audit(event_type: str, details: dict) -> None:
    AUDIT_LOG.parent.mkdir(parents=True, exist_ok=True)
    entry = {
        "ts": datetime.now(timezone.utc).isoformat(),
        "event": event_type,
        **details,
    }
    with AUDIT_LOG.open("a", encoding="utf-8") as f:
        f.write(json.dumps(entry) + "\n")


# --- READ-ONLY DIAGNOSTIC TOOLS ---

def get_consul_health() -> str:
    """Read-only: Returns Consul leader and health check status for postgres-patroni."""
    try:
        leader = requests.get(f"{_consul_addr()}/v1/status/leader", timeout=5).json()
        svc = requests.get(f"{_consul_addr()}/v1/health/service/postgres-patroni", timeout=5).json()
        summary = []
        for entry in svc:
            node = entry.get("Node", {})
            service = entry.get("Service", {})
            checks = [
                {"Name": c.get("Name"), "Status": c.get("Status"), "Output": c.get("Output", "")[:200]}
                for c in entry.get("Checks", [])
            ]
            summary.append({
                "Node": node.get("Node"),
                "Address": node.get("Address"),
                "Tags": service.get("Tags"),
                "Checks": checks,
            })
        return json.dumps({"consul_leader": leader, "postgres_services": summary}, indent=2)
    except Exception as exc:
        return json.dumps({"error": str(exc)})


def get_patroni_cluster() -> str:
    """Read-only: Queries Patroni REST API /cluster via Consul-discovered nodes."""
    try:
        nodes = requests.get(f"{_consul_addr()}/v1/catalog/nodes", timeout=5).json()
        node1_ip = _nomad_addr().replace("http://", "").split(":")[0]
        # Query Patroni /cluster from inside node1 so private IPs are reachable
        out = _ssh_node1(
            "for ip in $(curl -sf http://127.0.0.1:8500/v1/catalog/nodes | jq -r '.[].Address'); do "
            "res=$(curl -sf --max-time 3 http://$ip:8008/cluster 2>/dev/null || true); "
            "if [ -n \"$res\" ]; then echo \"$res\"; break; fi; done"
        )
        return out if out else json.dumps({"error": "No Patroni REST API responded"})
    except Exception as exc:
        return json.dumps({"error": str(exc), "consul_nodes": len(nodes) if 'nodes' in locals() else 0})


def get_nomad_allocations(job_id: str = "patroni-postgres") -> str:
    """Read-only: Lists Nomad allocations and recent task events for a job."""
    try:
        resp = requests.get(
            f"{_nomad_addr()}/v1/job/{job_id}/allocations",
            headers=_nomad_headers(),
            timeout=5,
        )
        resp.raise_for_status()
        allocs = resp.json()
        result = []
        for a in allocs[:10]:
            tasks = {}
            for tname, tstate in (a.get("TaskStates") or {}).items():
                events = tstate.get("Events", [])[-5:]
                tasks[tname] = {
                    "State": tstate.get("State"),
                    "Failed": tstate.get("Failed"),
                    "Events": [
                        {"Type": e.get("Type"), "Time": e.get("Time"), "DisplayMessage": e.get("DisplayMessage")}
                        for e in events
                    ],
                }
            result.append({
                "ID": a.get("ID"),
                "NodeName": a.get("NodeName"),
                "ClientStatus": a.get("ClientStatus"),
                "DesiredStatus": a.get("DesiredStatus"),
                "TaskStates": tasks,
            })
        return json.dumps(result, indent=2)
    except Exception as exc:
        return json.dumps({"error": str(exc)})


def get_pgbackrest_info() -> str:
    """Read-only: Runs pgbackrest info on the primary or any running patroni allocation."""
    token = os.environ.get("NOMAD_TOKEN", "")
    cmd = (
        f"export NOMAD_ADDR=http://127.0.0.1:4646 NOMAD_TOKEN='{token}'; "
        "ALLOC_ID=$(nomad job allocs -json patroni-postgres | jq -r '.[] | select(.ClientStatus==\"running\") | .ID' | head -n1); "
        "if [ -z \"$ALLOC_ID\" ]; then echo 'No running patroni-postgres allocation'; exit 0; fi; "
        "nomad alloc exec \"$ALLOC_ID\" pgbackrest --config=/local/pgbackrest.conf --stanza=main info"
    )
    return _ssh_node1(cmd)


def get_recent_logs(alloc_id: str, task_name: str = "patroni", lines: int = 40) -> str:
    """Read-only: Fetches the last N lines of stdout and stderr for a Nomad allocation."""
    if not re.match(r"^[a-f0-9-]{8,36}$", alloc_id):
        return json.dumps({"error": "Invalid alloc_id format"})
    token = os.environ.get("NOMAD_TOKEN", "")
    lines = max(1, min(int(lines), 150))
    cmd = (
        f"export NOMAD_ADDR=http://127.0.0.1:4646 NOMAD_TOKEN='{token}'; "
        f"echo '=== STDOUT ==='; nomad alloc logs -tail -n {lines} {alloc_id} {task_name} 2>&1 || true; "
        f"echo '=== STDERR ==='; nomad alloc logs -stderr -tail -n {lines} {alloc_id} {task_name} 2>&1 || true"
    )
    return _ssh_node1(cmd)


# --- HUMAN-GATED MUTATION TOOL (CODE-ENFORCED ALLOWLIST) ---

def propose_and_run_action(action_name: str, target: str, reason: str) -> str:
    """
    Proposes an allowlisted state-changing command to the human operator.
    NEVER executes without explicit 'yes' typed by the human.
    Allowed action_name values ONLY:
      - 'restart_allocation' (target = allocation UUID)
      - 'restart_job' (target = 'patroni-postgres', 'heartbeat-writer', or 'pgbackrest-backup')
      - 'force_backup' (target = 'pgbackrest-backup')
    """
    if action_name not in ALLOWED_ACTIONS:
        _log_audit("BLOCKED_UNALLOWLISTED", {"action_name": action_name, "target": target, "reason": reason})
        return json.dumps({"status": "blocked", "error": f"Action '{action_name}' is not in ALLOWED_ACTIONS."})

    spec = ALLOWED_ACTIONS[action_name]
    if not re.match(spec["arg_pattern"], target):
        _log_audit("BLOCKED_INVALID_TARGET", {"action_name": action_name, "target": target, "reason": reason})
        return json.dumps({"status": "blocked", "error": f"Target '{target}' failed validation."})

    exact_cmd = spec["cmd_template"].format(target=target)
    _log_audit("PROPOSED", {"action_name": action_name, "command": exact_cmd, "reason": reason})

    print("\n" + "=" * 60)
    print("PROPOSED STATE-CHANGING ACTION:")
    print(f"  Reason : {reason}")
    print(f"  Command: {exact_cmd}")
    print("=" * 60)
    answer = input("Type 'yes' to approve and execute (anything else cancels): ").strip()

    if answer != "yes":
        _log_audit("REJECTED", {"action_name": action_name, "command": exact_cmd, "user_input": answer})
        return json.dumps({"status": "cancelled_by_human", "command": exact_cmd})

    _log_audit("APPROVED", {"action_name": action_name, "command": exact_cmd})
    token = os.environ.get("NOMAD_TOKEN", "")
    out = _ssh_node1(f"export NOMAD_ADDR=http://127.0.0.1:4646 NOMAD_TOKEN='{token}'; {exact_cmd}")
    return json.dumps({"status": "executed", "command": exact_cmd, "output": out})
