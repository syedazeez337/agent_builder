#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
export PYTHONPATH="/data/home/ab"
export AB_AGENT_BIN="${AB_AGENT_BIN:-/data/home/ab/ab_agent_rel_114/ab_agent/bin/ab_agent}"
export SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"

ENDPOINT_BASE="${ENDPOINT_BASE:?Set ENDPOINT_BASE to https://....trycloudflare.com}"
ENDPOINT_BASE="${ENDPOINT_BASE%/}"
export MODAL_CHAT_ENDPOINT="${ENDPOINT_BASE}/v1/chat/completions"
export MODAL_API_KEY="${ENDPOINT_API_KEY:-colab-local}"
export MODAL_MODEL="${ENDPOINT_MODEL:-spark2.6}"

RUN_TAG="${RUN_TAG:-$(date -u +%Y%m%d_%H%M%S)}"
LOG="/data/home/ab/tb20_spark_colab_${RUN_TAG}.log"
JSONL="/data/home/ab/tb20_spark_colab_${RUN_TAG}.jsonl"
JOBS_DIR="/data/home/ab/jobs_tb20_spark_colab_${RUN_TAG}"
mkdir -p "$JOBS_DIR"
cd /data/home/ab

TASKS=(
  "log-summary-date-ranges"
  "fix-code-vulnerability"
  "polyglot-c-py"
  "regex-log"
  "sqlite-with-gcov"
  "configure-git-webserver"
  "chess-best-move"
  "build-cython-ext"
  "qemu-startup"
  "qemu-alpine-ssh"
)

if [ "$#" -gt 0 ]; then
  TASKS=("$@")
fi

echo "START_TB20_SPARK_COLAB $(date -u +%FT%TZ) ENDPOINT_BASE=${ENDPOINT_BASE} MODEL=${MODAL_MODEL} BIN=${AB_AGENT_BIN} TASKS=${TASKS[*]}" | tee -a "$LOG"

for task in "${TASKS[@]}"; do
  echo "=== TASK: ${task} ($(date -u +%FT%TZ)) ===" | tee -a "$LOG"

  echo "--- ARM 1: microsoft/FreeHand (${task}) ---" | tee -a "$LOG"
  harbor run -d terminal-bench-sample@2.0 --include-task-name "$task" -n 1 --quiet \
    -o "$JOBS_DIR" --job-name "fh_${task}" \
    -a freehand.integrations.harbor:FreehandAgent \
    -m "openai/${MODAL_MODEL}" \
    --ae "MODAL_API_KEY=${MODAL_API_KEY}" \
    --ae "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt" \
    --ak "provider=openai-chat" \
    --ak "api_base=${ENDPOINT_BASE}/v1" \
    --ak "api_key_env=MODAL_API_KEY" \
    --ak "model=${MODAL_MODEL}" \
    >> "$LOG" 2>&1 || true

  echo "--- ARM 2: ab_agent --mode native (${task}) ---" | tee -a "$LOG"
  harbor run -d terminal-bench-sample@2.0 --include-task-name "$task" -n 1 --quiet \
    -o "$JOBS_DIR" --job-name "ab_native_${task}" \
    -a ab_agent_modal_harbor:AbAgentNative \
    -m "${MODAL_MODEL}" \
    --ak "endpoint=${MODAL_CHAT_ENDPOINT}" \
    --ak "model=${MODAL_MODEL}" \
    --ak "max_turns=60" \
    --ak "wall_ms=600000" \
    >> "$LOG" 2>&1 || true

  echo "--- ARM 3: ab_agent --mode freehand (${task}) ---" | tee -a "$LOG"
  harbor run -d terminal-bench-sample@2.0 --include-task-name "$task" -n 1 --quiet \
    -o "$JOBS_DIR" --job-name "ab_freehand_${task}" \
    -a ab_agent_modal_harbor:AbAgentFreehand \
    -m "${MODAL_MODEL}" \
    --ak "endpoint=${MODAL_CHAT_ENDPOINT}" \
    --ak "model=${MODAL_MODEL}" \
    --ak "max_turns=60" \
    --ak "wall_ms=600000" \
    >> "$LOG" 2>&1 || true

  python3 - "$JOBS_DIR" "$task" "$JSONL" <<'PY' | tee -a "$LOG"
import glob, json, sys
from datetime import datetime

jobs_dir, task, jsonl_path = sys.argv[1], sys.argv[2], sys.argv[3]
rows = []
for prefix, label in [
    ("fh", "microsoft/FreeHand"),
    ("ab_native", "ab_agent --mode native"),
    ("ab_freehand", "ab_agent --mode freehand"),
]:
    paths = glob.glob(f"{jobs_dir}/{prefix}_{task}/*/result.json")
    if not paths:
        print(f"  {task} | {label:24s} | NO_RESULT")
        continue
    d = json.load(open(paths[0]))
    vr = (d.get("verifier_result") or {}).get("rewards") or {}
    reward = vr.get("reward", None)
    ar = d.get("agent_result") or {}
    meta = ar.get("metadata") or {}
    exc = (d.get("exception_info") or {}).get("exception_type")
    turns = meta.get("turns")
    in_toks = ar.get("n_input_tokens") or meta.get("input_tokens") or 0
    out_toks = ar.get("n_output_tokens") or 0
    toks = meta.get("tokens") or (in_toks + out_toks)
    wall_s = round((meta.get("wall_ms") or 0) / 1000.0, 1) if meta.get("wall_ms") else None
    status = meta.get("status")
    reason = meta.get("reason")
    row = {
        "task": task,
        "arm": label,
        "model": "XHToken/Spark-X2.6-4B",
        "reward": reward,
        "status": status,
        "reason": reason,
        "exception": exc,
        "turns": turns,
        "tokens": toks,
        "input_tokens": in_toks,
        "output_tokens": out_toks,
        "wall_s": wall_s,
    }
    rows.append(row)
    print(f"  {task} | {label:24s} | reward={reward} | status={status} | reason={reason} | exc={exc} | turns={turns} | tokens={toks}")

with open(jsonl_path, "a", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r) + "\n")
PY

  docker container prune -f >/dev/null 2>&1 || true
  docker image prune -af >/dev/null 2>&1 || true
  docker builder prune -af >/dev/null 2>&1 || true
  df -h / | tail -n 1 | tee -a "$LOG"
done

echo "DONE_TB20_SPARK_COLAB $(date -u +%FT%TZ) JSONL=${JSONL}" | tee -a "$LOG"
