# Terminal-Bench 2.0 3-Arm Evaluation: `thinkingmachines/Inkling-2-Mini` on Modal B200 + Instabox

Evaluated `thinkingmachines/Inkling-2-Mini` (26.4B total / ~3.4B-5.4B active looped MoE in NVFP4/MXFP8, official `vllm/vllm-openai:inkling-2-mini` image, `--reasoning-parser inkling --tool-call-parser inkling --enable-auto-tool-choice --max-model-len 131072 --speculative-config '{"method":"dspark","num_speculative_tokens":7,"draft_sample_method":"probabilistic"}'`) hosted on Modal (`B200`) against Official Harbor `terminal-bench-sample@2.0` (10 tasks, 30 trials) executed on Instabox `box-c40b62` (4 vCPU, 8 GiB RAM, Harbor `0.27.0`).

Raw JSONL: [tb20_inkling2_mini_results.jsonl](file:///C:/Users/Azeez/agent_builder/docs/benchmarks/tb20_inkling2_mini_results.jsonl)

---

## Executive Summary (10 Tasks / 30 Trials)

| Arm | Pass Rate | Container Crashes | Mean Turns | Mean Tokens | Mean Wall Time | Key Outcome |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`ab_agent --mode native`** (`#114`) | **50.0% (5/10)** | **0/10** | **24.2** | **489.9k** | 111.3s | Best overall (+10 pp over MS FreeHand and `:freehand`; lowest tokens) |
| **`ab_agent --mode freehand`** (`#114`) | 40.0% (4/10) | **0/10** | 24.3 | 624.9k | **106.4s** | 0 crashes, fastest mean wall time, 3 `:incomplete_turn` aborts |
| **`microsoft/FreeHand`** (`0.1.1`) | 40.0% (4/10) | 3/10 | 44.1* | 867.0k* | 244.1s* | 3 startup crashes (`0` tokens), 1 `AgentTimeoutError` (900s) |

*Note: `microsoft/FreeHand` means are computed over the 7 non-crash runs. Both `ab_agent` arms ran with `max_turns=60`, `wall_ms=600000` (10 min cap) from the host OTP 29 release (`ab_agent_release_114.tar.gz`) over `docker exec`/`docker cp`.*

---

## Per-Task 3-Arm Results (`terminal-bench-sample@2.0`)

| Task | `microsoft/FreeHand` (Score / t / Tok / s) | `ab_agent :native` (Score / t / Tok / s) | `ab_agent :freehand` (Score / t / Tok / s) |
| :--- | :---: | :---: | :---: |
| `log-summary-date-ranges` | **1.0 / 9t / 29k / 14.1s** | **1.0 / 11t / 80k / 17.5s** | **1.0 / 8t / 30k / 11.7s** |
| `fix-code-vulnerability` | **1.0 / 18t / 143k / 22.3s** | **1.0 / 28t / 295k / 31.0s** | **1.0 / 15t / 114k / 19.0s** |
| `polyglot-c-py` | 0.0 (crash, 0.6s) | 0.0 (`:incomplete_turn`, 1t, 18k) | 0.0 (`:incomplete_turn`, 1t, 17k) |
| `regex-log` | 0.0 (crash, 0.7s) | **1.0 / 10t / 123k / 57.6s** (`:provider_unavailable`) | 0.0 (`:incomplete_turn`, 2t, 18k) |
| `sqlite-with-gcov` | 0.0 (crash, 0.7s) | **1.0 / 40t / 469k / 95.0s** | **1.0 / 30t / 374k / 87.2s** |
| `configure-git-webserver` | 0.0 / 19t / 89k / 50.1s | 0.0 / 45t / 1,008k / 83.0s | 0.0 / 28t / 457k / 76.6s |
| `chess-best-move` | **1.0 / 34t / 348k / 128.5s** | 0.0 (`:provider_unavailable`, 21t, 183k) | 0.0 (`:incomplete_turn`, 38t, 1,000k) |
| `build-cython-ext` | **1.0 / 70t / 1,857k / 187.8s** | **1.0 / 60t / 2,554k / 142.2s** | **1.0 / 60t / 2,163k / 144.5s** |
| `qemu-startup` | 0.0 (timeout, 98t, 2,825k, 900.2s) | 0.0 (`:provider_unavailable`, 8t, 25k) | None (`RuntimeError` after 60t, 2,076k) |
| `qemu-alpine-ssh` | 0.0 / 61t / 779k / 405.8s | 0.0 (`:tool_outcome_unknown`, 18t, 145k, 600.4s) | 0.0 (`:model_outcome_unknown`, 1t, 0k, 45.7s) |
| **Aggregate (N = 10)** | **40.0% (4/10)** | **50.0% (5/10)** | **40.0% (4/10)** |

---

## Key Findings

### 1. Modal Deployment Fixes for `Inkling-2-Mini`
- **Issue 1 (`--kv-cache-dtype fp8`):** `Inkling2Attention` raises `ValueError: Inkling2 KV cache dtype must be one of ('auto', 'bfloat16')`. Removing `--kv-cache-dtype fp8` resolved model initialization.
- **Issue 2 (H100 `sm_90` missing cubin):** The official `vllm/vllm-openai:inkling-2-mini` image omits Hopper (`sm_90`) cubins for `csrc/inkling2/conv_mix.cu`, failing during `profile_run` on Modal H100 with `RuntimeError: launch, /workspace/csrc/inkling2/conv_mix.cu:978, no kernel image is available for execution on the device`.
- **Fix:** Switching to Modal `B200` (`sm_100`) resolved the kernel mismatch immediately with zero image rebuild, loaded weights in 22.1s (`21.68 GiB` VRAM, `133.02 GiB` KV cache, FlashAttention 4), and ran all 30 benchmark trials with 0 vLLM server errors (0.6-1.0s/turn, 88.7% prefix cache hit rate, DSpark mean acceptance length 4.3-4.9 tokens).

### 2. Model & Harness Performance
- **`ab_agent --mode native` led overall (50% vs 40% MS FreeHand and 40% `:freehand`):**
  - Unlike `Spark-X2.6-4B` (where `:native` dropped to 20%), `Inkling-2-Mini` used native structured tools efficiently, matching or beating `:freehand` on turns (24.2 vs 24.3) and using 22% fewer tokens (489.9k vs 624.9k) and 43% fewer tokens than non-crash MS FreeHand (867.0k).
  - Both `ab_agent` arms had 0 container startup crashes, whereas `microsoft/FreeHand` crashed on the same 3 containers (`polyglot-c-py`, `regex-log`, `sqlite-with-gcov`).
- **Concrete harness gaps confirmed across both models:**
  1. **`:incomplete_turn` immediate abort (4/20 `ab_agent` trials):** Both `:native` and `:freehand` aborted on turn 1 of `polyglot-c-py`, plus `:freehand` on `regex-log` (turn 2) and `chess-best-move` (turn 38). A bounded retry/nudge on incomplete turns is the highest-leverage harness fix.
  2. **`:provider_unavailable` mid-run halt (3/10 `:native` trials):** Hit on `regex-log` (turn 10, still passed), `chess-best-move` (turn 21), and `qemu-startup` (turn 8). Needs bounded transient backoff/retry before halting.
  3. **`:model_outcome_unknown` on turn 1 (`qemu-alpine-ssh`, `:freehand`):** Halted at 45.7s with 0 tokens instead of retrying the initial request.

---

## Infrastructure & Cost Summary

- **Modal compute:** H100 attempt ran ~7.7 min (~$0.50) before hitting `conv_mix.cu` `sm_90` error and being stopped. B200 (`inkling-2-mini-b200`) ran 92.8 min total (6.7 min cold-start JIT warmup + 78.1 min 30-trial benchmark + ~8 min verification/teardown) for an estimated **~$9.67** (~$10.17 combined, covered by remaining ~$16.06 Starter credits; $0.00 billed).
- **Clean shutdown:** Both `inkling-2-mini-h100` and `inkling-2-mini-b200` are stopped (0 active containers). `box-c40b62` disk held steady at 61% (5.9 GiB free) and is cleanly paused.
