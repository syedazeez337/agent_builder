# Terminal-Bench 2.0 3-Arm Evaluation: `XHToken/Spark-X2.6-4B` on Colab A100 + Instabox

Evaluated `XHToken/Spark-X2.6-4B` (4B BF16, SGLang in Python 3.12 venv, `--tool-call-parser spark25 --reasoning-parser qwen3 --context-length 131072 --mem-fraction-static 0.80`) hosted on Google Colab (`NVIDIA A100-SXM4-40GB`, 102.2 warm decode tokens/sec) connected via a direct `chisel` reverse WebSocket tunnel to Instabox `box-c40b62` (4 vCPU, 8 GiB RAM, Harbor `0.27.0`) against Official Harbor `terminal-bench-sample@2.0` (10 tasks, 30 trials).

Raw JSONL: [tb20_spark_x26_4b_colab_a100_results.jsonl](file:///C:/Users/Azeez/agent_builder/docs/benchmarks/tb20_spark_x26_4b_colab_a100_results.jsonl)

---

## Executive Summary (10 Tasks / 30 Trials)

| Arm | Pass Rate | Container / Startup Crashes | Mean Turns | Mean Tokens | Mean Wall Time | Key Outcome |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`ab_agent --mode freehand`** (`#114`) | **70.0% (7/10)** | **0/10** | **27.8** | **787.1k** | **376.3s** | Best overall (+60 pp over MS FreeHand, +40 pp over `:native`, +20 pp over prior Modal H100 run) |
| **`ab_agent --mode native`** (`#114`) | 30.0% (3/10) | **0/10** | 40.5 | 1,158.7k | 390.4s | 0 crashes, solved `polyglot-c-py` (16t), `sqlite-with-gcov` (37t), and `configure-git-webserver` (52t) |
| **`microsoft/FreeHand`** (`0.1.1`) | 10.0% (1/10) | 5/10 | n/a | 845.6k* | 538.8s* | 5 crashes (`0` tokens), 2 `AgentTimeoutError`s (900s), passed `build-cython-ext` |

*Note: `microsoft/FreeHand` token and wall-time means are computed over the 5 non-crash trials. Both `ab_agent` arms ran with `max_turns=60`, `wall_ms=600000` (10 min cap) from the host OTP 29 release (`ab_agent_release_114.tar.gz`, commit `c7d068e`) over `docker exec`/`docker cp`. During an earlier interrupted shard before adding the Jupyter kernel keep-alive loop, `microsoft/FreeHand` passed `fix-code-vulnerability` (`1.0`, 322k tokens) and `ab_agent :native` also passed it (`1.0`, 44t), while in the clean uninterrupted rerun reported above both failed `fix-code-vulnerability` and `ab_agent :freehand` passed it.*

---

## Per-Task 3-Arm Results (`terminal-bench-sample@2.0`)

| Task | `microsoft/FreeHand` (Score / Tok / s) | `ab_agent :native` (Score / t / Tok / s) | `ab_agent :freehand` (Score / t / Tok / s) |
| :--- | :---: | :---: | :---: |
| `log-summary-date-ranges` | 0.0 / 206k / 237.0s | 0.0 (`:tool_outcome_unknown`, 27t, 483k, 341.1s) | **1.0 / 6t / 29k / 31.0s** |
| `fix-code-vulnerability` | 0.0 (error, 0 tok, 108.0s) | 0.0 (`:turn_budget`, 60t, 1,610k, 244.2s) | **1.0 / 13t / 120k / 66.4s** |
| `polyglot-c-py` | 0.0 (crash, 1.0s) | **1.0 / 16t / 116k / 108.7s** | **1.0 / 30t / 1,015k / 502.4s** |
| `regex-log` | 0.0 (crash, 1.1s) | 0.0 (`:model_outcome_unknown`, 1t, 0 tok, 180.1s) | **1.0 / 26t / 857k / 527.2s** |
| `sqlite-with-gcov` | 0.0 (crash, 1.0s) | **1.0 / 37t / 1,018k / 299.9s** | **1.0 / 14t / 132k / 111.1s** |
| `configure-git-webserver` | 0.0 (error, 7.5k, 184.3s) | **1.0 / 52t / 1,832k / 477.8s** | **1.0 / 36t / 815k / 355.8s** |
| `chess-best-move` | 0.0 (`AgentTimeoutError`, 822k, 900.2s) | 0.0 (`:turn_budget`, 60t, 2,120k, 584.8s) | 0.0 (`:model_outcome_unknown`, 41t, 1,705k, 600.0s) |
| `build-cython-ext` | **1.0 / 2,047k / 472.6s** | 0.0 (`:turn_budget`, 60t, 2,107k, 466.9s) | **1.0 / 60t / 1,894k / 368.7s** |
| `qemu-startup` | None (`RuntimeError`, 0 tok) | 0.0 (`:model_outcome_unknown`, 45t, 1,018k, 600.0s) | 0.0 (`:model_outcome_unknown`, 21t, 505k, 600.0s) |
| `qemu-alpine-ssh` | 0.0 (`AgentTimeoutError`, 1,145k, 900.1s) | 0.0 (`:tool_outcome_unknown`, 47t, 1,283k, 600.0s) | 0.0 (`:model_outcome_unknown`, 31t, 800k, 600.1s) |
| **Aggregate (N = 10)** | **10.0% (1/10)** | **30.0% (3/10)** | **70.0% (7/10)** |

---

## Key Findings

### 1. Model Capabilities (`XHToken/Spark-X2.6-4B` on Colab A100)
- **70% on Terminal-Bench 2.0 for a 4B model:** With `ab_agent --mode freehand`, `Spark-X2.6-4B` solved 7 of 10 real multi-step systems and build tasks (`log-summary-date-ranges`, `fix-code-vulnerability`, `polyglot-c-py`, `regex-log`, `sqlite-with-gcov`, `configure-git-webserver`, and `build-cython-ext`).
- **A100 40GB throughput:** Warm BF16 decode measured **102.2 tok/s** on `NVIDIA A100-SXM4-40GB` with SGLang continuous batching sustaining 91% to 94% GPU utilization across two concurrent Harbor shards.
- **Hard failure frontier:** The remaining 3 misses (`chess-best-move`, `qemu-startup`, `qemu-alpine-ssh`) all hit the 600s wall-clock cap (900s for `microsoft/FreeHand`) due to long reasoning bursts on A100 (~2x slower than H100's 210.7 tok/s).

### 2. Harness Comparison (`ab_agent` vs `microsoft/FreeHand`)
- **Zero container crashes across all 20 Elixir trials:** Running `ab_agent` from the host OTP 29 release over `docker exec`/`docker cp` avoided all 5 in-container Python crashes hit by `microsoft/FreeHand`.
- **`ab_agent --mode freehand` dominated efficiency and pass rate (70% vs 30% `:native` vs 10% MS FreeHand):** Used 31% fewer turns than `:native` (27.8 vs 40.5) and solved `log-summary-date-ranges` in 6 turns (31.0s) and `fix-code-vulnerability` in 13 turns (66.4s).
- **`ab_agent --mode native` beat `:freehand` on `polyglot-c-py` (16t / 116k / 108.7s vs 30t / 1,015k / 502.4s)** and improved from 20% to 30% overall, but still lost 3 tasks to `:turn_budget` (60 turns), 2 to `:tool_outcome_unknown` (per-command timeout), and 1 to a turn-1 `:model_outcome_unknown` (180s turn timeout). These match open issues `#115`, `#116`, and `#117`.

---

## Infrastructure & Compute Summary

- **Google Colab:** `H100` was not entitled on the account; `G4` returned HTTP 503 on 4 attempts; a second concurrent `A100` was refused (`Allocation refused: precondition failed`). Ran on a single `NVIDIA A100-SXM4-40GB` with two concurrent Harbor shards leveraging SGLang continuous batching and a 30s Jupyter kernel keep-alive loop.
- **Colab compute units used:** **27.22 compute units** (starting balance `200.00`, ending balance `172.78`, `0` active sessions).
- **Tunneling:** `cloudflared` quick tunnel hit HTTP 429 on Colab's shared IP and `localhost.run` rotated/dropped after ~2 minutes. Switching to a direct `chisel` reverse WebSocket tunnel from Colab to `box-c40b62` delivered zero tunnel drops for the entire run.
- **Instabox (`box-c40b62`):** Pruned Docker images cleanly (disk returned to 61% / 5.9 GiB free), unpublished temporary ports `8888`, `30001`, and `30002`, stopped `chisel`, and paused `box-c40b62`.
