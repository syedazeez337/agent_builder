import json
import os
import sys
import time
import urllib.request

BASE = os.environ.get("ENDPOINT_BASE", "").rstrip("/")
if not BASE:
    print("Set ENDPOINT_BASE (e.g. https://xxxx.trycloudflare.com)", file=sys.stderr)
    sys.exit(2)

MODEL = os.environ.get("ENDPOINT_MODEL", "spark2.6")
API_KEY = os.environ.get("ENDPOINT_API_KEY", "colab-local")


def req(path, payload=None, timeout=180):
    url = f"{BASE}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Authorization": f"Bearer {API_KEY}"}
    if payload is not None:
        headers["Content-Type"] = "application/json"
    r = urllib.request.Request(
        url, data=data, headers=headers, method="POST" if data else "GET"
    )
    with urllib.request.urlopen(r, timeout=timeout) as resp:
        return resp.status, json.loads(resp.read().decode("utf-8"))


print(f"1. Checking {BASE}/v1/models ...", flush=True)
t0 = time.time()
status, body = req("/v1/models", timeout=60)
print(
    f"   /v1/models OK ({status}) in {time.time() - t0:.2f}s: {json.dumps(body)}",
    flush=True,
)

print("2. Measuring chat completion speed + reasoning parser ...", flush=True)
t1 = time.time()
status, body = req(
    "/v1/chat/completions",
    {
        "model": MODEL,
        "messages": [
            {
                "role": "user",
                "content": "Write a 4-line poem about BEAM supervision trees and explain it in 2 sentences.",
            }
        ],
        "max_tokens": 256,
        "temperature": 0.2,
    },
)
dt = time.time() - t1
usage = body.get("usage", {})
comp_toks = usage.get("completion_tokens", 0)
msg = body["choices"][0]["message"]
tok_s = comp_toks / max(dt, 0.01)
print(
    f"   status={status} elapsed={dt:.2f}s completion_tokens={comp_toks} tok/s={tok_s:.1f}",
    flush=True,
)
print(f"   content={str(msg.get('content') or '')[:160]!r}", flush=True)
print(
    f"   reasoning={str(msg.get('reasoning_content') or msg.get('reasoning') or '')[:160]!r}",
    flush=True,
)

print("3. Testing tool calling (bash) ...", flush=True)
t2 = time.time()
status, body = req(
    "/v1/chat/completions",
    {
        "model": MODEL,
        "messages": [{"role": "user", "content": "Run `uname -a` using the bash tool."}],
        "tools": [
            {
                "type": "function",
                "function": {
                    "name": "bash",
                    "description": "Run a bash command",
                    "parameters": {
                        "type": "object",
                        "properties": {"command": {"type": "string"}},
                        "required": ["command"],
                    },
                },
            }
        ],
        "max_tokens": 256,
        "temperature": 0.0,
    },
)
dt2 = time.time() - t2
msg2 = body["choices"][0]["message"]
print(
    f"   status={status} elapsed={dt2:.2f}s finish_reason={body['choices'][0].get('finish_reason')}",
    flush=True,
)
print(f"   tool_calls={json.dumps(msg2.get('tool_calls'))}", flush=True)
if not msg2.get("tool_calls"):
    print("   ERROR: No tool_calls returned!", flush=True)
    sys.exit(2)

print("4. Testing multi-arg tool calling (edit_file) ...", flush=True)
t3 = time.time()
status, body = req(
    "/v1/chat/completions",
    {
        "model": MODEL,
        "messages": [
            {
                "role": "user",
                "content": "Replace 'foo' with 'bar' in src/app.py using edit_file.",
            }
        ],
        "tools": [
            {
                "type": "function",
                "function": {
                    "name": "edit_file",
                    "description": "Edit a file by replacing old_text with new_text",
                    "parameters": {
                        "type": "object",
                        "properties": {
                            "path": {"type": "string"},
                            "old_text": {"type": "string"},
                            "new_text": {"type": "string"},
                        },
                        "required": ["path", "old_text", "new_text"],
                    },
                },
            }
        ],
        "max_tokens": 256,
        "temperature": 0.0,
    },
)
dt3 = time.time() - t3
msg3 = body["choices"][0]["message"]
print(
    f"   status={status} elapsed={dt3:.2f}s tool_calls={json.dumps(msg3.get('tool_calls'))}",
    flush=True,
)
if not msg3.get("tool_calls"):
    print("   ERROR: No multi-arg tool_calls returned!", flush=True)
    sys.exit(2)

print("ALL COLAB SPARK-X2.6-4B VERIFICATION CHECKS PASSED!", flush=True)
