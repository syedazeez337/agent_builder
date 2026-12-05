import json
import os
import sys
import time
import urllib.request

BASE = os.environ.get(
    "MODAL_BASE",
    "https://syedazeez337--inkling-2-mini-b200-serve.us-east.modal.run",
).rstrip("/")
MODEL = os.environ.get("MODAL_MODEL", "inkling-2-mini")


def req(path, payload=None, timeout=600):
    url = f"{BASE}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if payload is not None else {}
    r = urllib.request.Request(
        url, data=data, headers=headers, method="POST" if data else "GET"
    )
    with urllib.request.urlopen(r, timeout=timeout) as resp:
        return resp.status, json.loads(resp.read().decode("utf-8"))


print(f"1. Warming up {BASE}/v1/models ...", flush=True)
t0 = time.time()
for attempt in range(1, 20):
    try:
        status, body = req("/v1/models", timeout=600)
        print(
            f"   /v1/models OK ({status}) in {time.time() - t0:.1f}s: {json.dumps(body)}",
            flush=True,
        )
        break
    except Exception as e:
        print(f"   attempt {attempt} failed after {time.time() - t0:.1f}s: {e}", flush=True)
        if attempt == 19:
            sys.exit(1)
        time.sleep(5)

print("2. Testing chat completion + speed ...", flush=True)
t1 = time.time()
status, body = req(
    "/v1/chat/completions",
    {
        "model": MODEL,
        "messages": [
            {
                "role": "user",
                "content": "Write a 4-line haiku-like poem about compilers and explain why it works in 2 sentences.",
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
print(
    f"   status={status} elapsed={dt:.2f}s completion_tokens={comp_toks} tok/s={comp_toks / max(dt, 0.01):.1f}",
    flush=True,
)
print(f"   content={msg.get('content')!r}", flush=True)
print(
    f"   reasoning={str(msg.get('reasoning_content') or msg.get('reasoning') or '')[:200]!r}",
    flush=True,
)

print("3. Testing tool calling ...", flush=True)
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

print("ALL VERIFICATION CHECKS PASSED!", flush=True)
