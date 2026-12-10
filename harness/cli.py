import inspect
import json
import os
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
import requests
from dotenv import load_dotenv

# Force IPv4 so API calls don't hang on networks with broken IPv6
_orig_getaddrinfo = socket.getaddrinfo
socket.getaddrinfo = lambda host, port, family=0, *args, **kwargs: _orig_getaddrinfo(
    host, port, socket.AF_INET, *args, **kwargs
)

import tools

ROOT_DIR = Path(__file__).resolve().parent.parent
ENV_PATH = ROOT_DIR / ".secrets" / ".env"
TRANSCRIPTS_DIR = ROOT_DIR / "harness" / "transcripts"

SYSTEM_PROMPT = """You are an on-call PostgreSQL + Nomad + Consul + Patroni SRE assistant.
Your job is to diagnose what is wrong and propose exact runbook steps.

RULES:
1. Always inspect the live cluster using your read-only tools BEFORE concluding anything:
   - get_consul_health
   - get_patroni_cluster
   - get_nomad_allocations
   - get_pgbackrest_info
   - get_recent_logs
2. Explain with evidence: quote the exact readings, node names, allocation IDs, status codes, or log lines you observed.
3. Propose exact runbook commands for the human engineer.
4. NEVER attempt to run state-changing commands on your own. Only call propose_and_run_action if the user explicitly asks you to execute a fix, and remember the user must type 'yes' to approve it.
"""


def _fn_to_openai_schema(fn) -> dict:
    sig = inspect.signature(fn)
    props = {}
    required = []
    for pname, param in sig.parameters.items():
        ptype = "integer" if param.annotation is int else "string"
        props[pname] = {"type": ptype}
        if param.default is inspect.Parameter.empty:
            required.append(pname)
    return {
        "type": "function",
        "function": {
            "name": fn.__name__,
            "description": (fn.__doc__ or "").strip(),
            "parameters": {
                "type": "object",
                "properties": props,
                "required": required,
            },
        },
    }


def _pick_groq_model(api_key: str) -> str:
    env_model = os.environ.get("GROQ_MODEL", "").strip()
    if env_model:
        return env_model
    preferred = [
        "llama-3.3-70b-versatile",
        "meta-llama/llama-4-scout-17b-16e-instruct",
        "llama-3.1-8b-instant",
        "qwen/qwen3-32b",
        "openai/gpt-oss-120b",
    ]
    try:
        r = requests.get(
            "https://api.groq.com/openai/v1/models",
            headers={"Authorization": f"Bearer {api_key}"},
            timeout=10,
        )
        if r.ok:
            available = {m["id"] for m in r.json().get("data", [])}
            for m in preferred:
                if m in available:
                    return m
            for mid in sorted(available):
                if not any(x in mid for x in ("whisper", "guard", "tts", "playai")):
                    return mid
    except Exception:
        pass
    return "llama-3.1-8b-instant"


def _run_groq_chat(api_key: str, model: str, tool_fns: list, transcript_path: Path) -> None:
    tool_map = {fn.__name__: fn for fn in tool_fns}
    tool_schemas = [_fn_to_openai_schema(fn) for fn in tool_fns]
    messages = [{"role": "system", "content": SYSTEM_PROMPT}]
    transcript_lines = [f"# AI Ops Harness Transcript (provider=groq, model={model})\n\n"]

    print(f"AI Ops Harness ready (provider=groq, model={model}). Type 'exit' to quit.")
    print(f"Transcript will be saved to: {transcript_path}\n")

    while True:
        try:
            user_input = input("oncall> ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if not user_input:
            continue
        if user_input.lower() in ("exit", "quit"):
            break

        transcript_lines.append(f"## User\n{user_input}\n\n")
        messages.append({"role": "user", "content": user_input})

        while True:
            resp = None
            for attempt in range(4):
                resp = requests.post(
                    "https://api.groq.com/openai/v1/chat/completions",
                    headers={
                        "Authorization": f"Bearer {api_key}",
                        "Content-Type": "application/json",
                    },
                    json={
                        "model": model,
                        "messages": messages,
                        "tools": tool_schemas,
                        "tool_choice": "auto",
                        "temperature": 0.1,
                    },
                    timeout=60,
                )
                if resp.status_code == 429 and attempt < 3:
                    print("  [rate-limit] Groq TPM limit hit, waiting 15s to retry...")
                    time.sleep(15)
                    continue
                break
            if not resp.ok:
                print(f"Groq API error {resp.status_code}: {resp.text}")
                break

            msg = resp.json()["choices"][0]["message"]
            messages.append(msg)
            tool_calls = msg.get("tool_calls") or []

            if not tool_calls:
                reply = msg.get("content") or "(No text response)"
                print(f"\n{reply}\n")
                transcript_lines.append(f"## Assistant\n{reply}\n\n")
                break

            for tc in tool_calls:
                fname = tc["function"]["name"]
                fargs = json.loads(tc["function"].get("arguments") or "{}")
                print(f"  [tool] {fname}({fargs})")
                if fname in tool_map:
                    fn = tool_map[fname]
                    valid_params = set(inspect.signature(fn).parameters.keys())
                    clean_args = {k: v for k, v in fargs.items() if k in valid_params}
                    try:
                        result = fn(**clean_args)
                    except Exception as exc:
                        result = json.dumps({"error": str(exc)})
                else:
                    result = json.dumps({"error": f"Unknown tool {fname}"})
                transcript_lines.append(f"### Tool `{fname}`\nArgs: `{fargs}`\n```\n{result[:2500]}\n```\n\n")
                messages.append({
                    "role": "tool",
                    "tool_call_id": tc["id"],
                    "content": result[:1800],
                })

        transcript_path.write_text("".join(transcript_lines), encoding="utf-8")

    print(f"Saved transcript to {transcript_path}")


def _run_gemini_chat(api_key: str, model: str, tool_fns: list, transcript_path: Path) -> None:
    from google import genai
    from google.genai import types

    if model == "gemini-2.5-flash":
        model = "gemini-3.5-flash-lite"

    client = genai.Client(api_key=api_key)
    transcript_lines = [f"# AI Ops Harness Transcript (provider=gemini, model={model})\n\n"]
    chat = client.chats.create(
        model=model,
        config=types.GenerateContentConfig(
            system_instruction=SYSTEM_PROMPT,
            tools=tool_fns,
            temperature=0.1,
        ),
    )

    print(f"AI Ops Harness ready (provider=gemini, model={model}). Type 'exit' to quit.")
    print(f"Transcript will be saved to: {transcript_path}\n")

    while True:
        try:
            user_input = input("oncall> ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if not user_input:
            continue
        if user_input.lower() in ("exit", "quit"):
            break

        transcript_lines.append(f"## User\n{user_input}\n\n")
        response = chat.send_message(user_input)
        reply = response.text or "(No text response)"
        print(f"\n{reply}\n")
        transcript_lines.append(f"## Assistant\n{reply}\n\n")
        transcript_path.write_text("".join(transcript_lines), encoding="utf-8")

    print(f"Saved transcript to {transcript_path}")


def main() -> None:
    if not ENV_PATH.exists():
        print(f"ERROR: Missing {ENV_PATH}. Copy .secrets/.env.example to .secrets/.env.")
        sys.exit(1)

    load_dotenv(ENV_PATH)

    tool_fns = [
        tools.get_consul_health,
        tools.get_patroni_cluster,
        tools.get_nomad_allocations,
        tools.get_pgbackrest_info,
        tools.get_recent_logs,
        tools.propose_and_run_action,
    ]

    TRANSCRIPTS_DIR.mkdir(parents=True, exist_ok=True)
    ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    transcript_path = TRANSCRIPTS_DIR / f"session-{ts}.md"

    groq_key = os.environ.get("GROQ_API_KEY", "").strip()
    gemini_key = os.environ.get("GEMINI_API_KEY", "").strip()

    if groq_key and "paste-your" not in groq_key:
        model = _pick_groq_model(groq_key)
        _run_groq_chat(groq_key, model, tool_fns, transcript_path)
    elif gemini_key and "paste-your" not in gemini_key:
        model = os.environ.get("GEMINI_MODEL", "gemini-3.5-flash-lite")
        _run_gemini_chat(gemini_key, model, tool_fns, transcript_path)
    else:
        print("ERROR: Set GROQ_API_KEY (free at https://console.groq.com) or GEMINI_API_KEY in .secrets/.env")
        sys.exit(1)


if __name__ == "__main__":
    main()
