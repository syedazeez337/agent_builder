# Terminal-Bench 2.0 3-Arm Evaluation: `XHToken/Spark-X2.6-4B` on Modal H100 + Instabox

Evaluated `XHToken/Spark-X2.6-4B` (4B BF16, SGLang `nightly-dev-cu13-20260827-20621aa1`, `--tool-call-parser spark25 --reasoning-parser qwen3 --context-length 131072`) hosted on Modal (`H100`, 210.7 decode tokens/sec) against Official Harbor `terminal-bench-sample@2.0` (10 tasks, 30 trials) executed on Instabox `box-c40b62` (4 vCPU, 8 GiB RAM, Harbor `0.27.0`).

Raw JSONL: [tb20_spark_x26_4b_results.jsonl](file:///C:/Users/Azeez/agent_builder/docs/benchmarks/tb20_spark_x26_4b_results.jsonl)

---

## Executive Summary (10 Tasks / 30 Trials)

| Arm | Pass Rate | Container Crashes | Mean Turns | Mean Tokens | Mean Wall Time | Key Outcome |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`ab_agent --mode freehand`** (`#114`) | **50.0% (5/10)** | **0/10** | **26.0** | **602.1k** | 199.3s | Best overall (+20 pp over MS FreeHand, +30 pp over `:native`) |
| **`microsoft/FreeHand`** (`0.1.1`) | 30.0% (3/10) | 3/10 | 38.9* | 682.5k* | 431.6s* | 3 startup crashes (`0` tokens), 3 `AgentTimeoutError`s |
| **`ab_agent --mode native`** (`#114`) | 20.0% (2/10) | **0/10** | 39.6 | 1,045.7k | **180.7s** | 0 crashes, fastest mean wall time, but 4/10 hit 60-turn cap |

*Note: `microsoft/FreeHand` means are computed over the 7 non-crash runs. Both `ab_agent` arms ran with `max_turns=60`, `wall_ms=600000` (10 min cap) from the host OTP 29 release (`ab_agent_release_114.tar.gz`) over `docker exec`/`docker cp`.*

---

## Per-Task 3-Arm Results (`terminal-bench-sample@2.0`)

| Task | `microsoft/FreeHand` (Score / t / Tok / s) | `ab_agent :native` (Score / t / Tok / s) | `ab_agent :freehand` (Score / t / Tok / s) |
| :--- | :---: | :---: | :---: |
| `log-summary-date-ranges` | 0.0 / 9t / 78k / 16.1s | 0.0 / 43t / 970k / 119.0s | **1.0 / 17t / 178k / 56.4s** |
| `fix-code-vulnerability` | **1.0 / 19t / 160k / 51.9s** | **1.0 / 21t / 410k / 58.4s** | **1.0 / 15t / 211k / 29.0s** |
| `polyglot-c-py` | 0.0 (crash, 0.2s) | 0.0 / 22t / 234k / 62.8s | **1.0 / 33t / 1,158k / 246.9s** |
| `regex-log` | 0.0 (crash, 0.2s) | 0.0 (`:incomplete_turn`, 1t, 18k) | **1.0 / 13t / 236k / 101.4s** |
| `sqlite-with-gcov` | 0.0 (crash, 0.2s) | **1.0 / 36t / 810k / 360.0s** | **1.0 / 17t / 119k / 76.8s** |
| `configure-git-webserver` | **1.0 / 45t / 426k / 137.4s** | 0.0 / 33t / 615k / 112.6s | 0.0 / 19t / 230k / 95.5s |
| `chess-best-move` | 0.0 (timeout, 42t, 1,283k, 875s) | 0.0 (`:turn_budget`, 60t, 2,159k) | 0.0 (`:tool_outcome_unknown`, 55t, 1,892k) |
| `build-cython-ext` | **1.0 / 56t / 998k / 184.5s** | 0.0 (`:turn_budget`, 60t, 1,847k) | 0.0 (`:model_outcome_unknown`, 20t, 189k) |
| `qemu-startup` | 0.0 (timeout, 52t, 830k, 861s) | 0.0 (`:turn_budget`, 60t, 2,070k) | 0.0 / 35t / 912k / 171.0s |
| `qemu-alpine-ssh` | 0.0 (timeout, 49t, 1,001k, 895s) | 0.0 (`:turn_budget`, 60t, 1,323k) | 0.0 (`:model_outcome_unknown`, 36t, 896k, 600s) |
| **Aggregate (N = 10)** | **30.0% (3/10)** | **20.0% (2/10)** | **50.0% (5/10)** |

---

## Key Findings

### 1. How `XHToken/Spark-X2.6-4B` performed
- **Strong for a 4B model:** Achieved **50% (5/10)** on Terminal-Bench 2.0 with `ab_agent --mode freehand` (compared to 80% for DeepSeek V4.1 Flash on the same 10 tasks), solving real multi-step build, C/Python polyglot, regex, security patching, and `gcov` tasks.
- **Inference speed:** On Modal L4 (300 GB/s), BF16 decode was only **26.6 tok/s**, which caused long thinking turns to time out. Switching to Modal H100 (3,350 GB/s) raised decode speed to **210.7 tok/s** (~8x faster).
- **Tool calling:** SGLang's `--tool-call-parser spark25` + `--reasoning-parser qwen3` worked cleanly across both `ab_agent` and `microsoft/FreeHand`.

### 2. How our harness (`ab_agent`) performed with this model
- **`ab_agent --mode freehand` won decisively (50% vs 30% MS FreeHand, 0 crashes vs 3):**
  - Eliminated all 3 in-container Python startup crashes (`polyglot-c-py`, `regex-log`, `sqlite-with-gcov`) and solved all 3 cleanly.
  - Also solved `log-summary-date-ranges` (17 turns, 178k tokens) where both MS FreeHand and `:native` failed.
  - Used 33% fewer turns (26.0 vs 38.9) and 2.2x less wall time (199.3s vs 431.6s) than non-crash MS FreeHand runs.
- **Concrete harness gaps exposed by a 4B reasoning model:**
  1. **`ab_agent --mode native` turn inflation on small models (20% pass rate, 4/10 `:turn_budget`):** Without shell pipelines, a 4B model spends 2x to 3x more turns inspecting and verifying (`log-summary-date-ranges`: 43t vs 17t; `sqlite-with-gcov`: 36t vs 17t) and hits the 60-turn cap on `build-cython-ext`, `chess-best-move`, and both QEMU tasks.
  2. **`:incomplete_turn` on turn 1 (`regex-log`, `:native`):** Spark-X2.6-4B hit an incomplete/truncated first turn and `:native` aborted immediately instead of retrying or nudging the model.
  3. **`:model_outcome_unknown` on `:freehand` (`build-cython-ext`, `qemu-alpine-ssh`):** On `build-cython-ext` (which MS FreeHand passed at turn 56), `:freehand` halted at turn 20 on a provider stream timeout instead of retrying or tolerating longer single-turn reasoning bursts.

---

## Infrastructure & Cost Summary

- **Modal compute:** Deployed on `L4` (smoke test), upgraded to `H100` (`spark-x26-4b-h100`) for the full 30-trial run, then stopped cleanly.
- **Net Modal credits used:** **`$11.77`** (all covered by Starter monthly credits; `$0.00` billed; **`$16.54`** remaining for December 2026).
- **Instabox:** Ran on `box-c40b62` (free plan, 0 Freestyle credits used), pruned Docker images after each task (disk held steady at 61% / 5.9 GiB free), and paused `box-c40b62` cleanly upon completion.
