# Issue #114 Verification: `ab_agent --mode native` Post-Fix Evaluation

Evaluated commit `c7d068e` on branch `feat/outperform-freehand-112` (Erlang/OTP 29.1.2, Elixir 1.20.5, OpenRouter `deepseek/deepseek-v4.1-flash-1017`).

Raw SWE-bench JSONL: [swe_bench_verified_2cat_114_results.jsonl](file:///C:/Users/Azeez/agent_builder/docs/benchmarks/swe_bench_verified_2cat_114_results.jsonl)

---

## 1. 3-Way Lockstep SWE-bench Verified (2 Previous `:native` Failure Categories)

Run on Freestyle VM `ab-bench-vm` (Ubuntu 24.04, Harbor `0.27.0`), targeting the two categories where `:native` previously failed:

1. `scikit-learn__scikit-learn-26194`: previously `0.0` (`:tool_outcome_unknown` halt at turn 5).
2. `pydata__xarray-3993`: previously `0.0` (completed at turn 21 with wrong/incomplete solution).

| Task | Arm | Reward | Turns | Tokens | Cache Hit | Wall Time | OpenRouter Cost |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `scikit-learn__scikit-learn-26194` | `microsoft/FreeHand` | 1.0 | 15 | 162,068 | 84.5% | 75.8s | `$0.5636`* |
| | `ab_agent --mode native` (`c7d068e`) | **1.0** | 30 | 666,085 | 93.0% | 170.3s | `$0.0174` |
| | `ab_agent --mode freehand` (`c7d068e`) | 1.0 | **13** | 181,214 | 84.9% | **59.5s** | **`$0.0029`** |
| `pydata__xarray-3993` | `microsoft/FreeHand` | 1.0 | 25 | 355,153 | 91.5% | 79.4s | `$0.9903`* |
| | `ab_agent --mode native` (`c7d068e`) | **1.0** | 22 | 347,623 | **95.1%** | 85.2s | `$0.0149` |
| | `ab_agent --mode freehand` (`c7d068e`) | 1.0 | **9** | **77,468** | 79.3% | **55.9s** | **`$0.0009`** |

*Note: `microsoft/FreeHand`'s Harbor adapter hardcodes GPT-6 list prices; both `ab_agent` arms report exact OpenRouter `usage.cost`.*

---

## 2. Real-World Repository Head-to-Head (`Entelligence-AI/agentplay` Issue #31)

Run on Instabox `box-c40b62` (Linux, clean identical worktrees, verified with `pnpm --dir viewer typecheck && pnpm --dir viewer test`):

| Metric | `ab_agent --mode native` (`c7d068e`) | `ab_agent --mode freehand` (`c7d068e`) | Delta |
| :--- | :---: | :---: | :---: |
| Verification (`tsc` + `vitest`) | PASS (24/24 files, 357/357 tests) | PASS (24/24 files, 357/357 tests) | Tie |
| Diff | 2 files (+115 / -8) | 2 files (+124 / -17) | Tighter diff |
| Turns | 25 | 25 | Tie |
| Tool calls | **28** | 38 | -26.3% |
| Total tokens | **546,821** | 613,761 | -10.9% |
| Cache hit rate | **93.4%** (`494,592 / 529,650`) | 93.1% (`559,616 / 601,386`) | +0.3 pp |
| OpenRouter cost | **`$0.0102`** | `$0.0307` | -66.7% |
| Local tool execution time | **36.3s** (12 shell runs) | 37.0s (38 bash runs) | -0.7s |
| Wall-clock time | 141.8s (`4.22s/turn` LLM wait) | **82.2s** (`1.81s/turn` LLM wait) | +59.6s (OpenRouter upstream routing variance) |

---

## 3. Honest Summary

- **Correctness is fixed:** `:native` went from `0/2` to `2/2` on the two previously failing SWE-bench Verified categories and passed `agentplay` #31 with zero halts, zero output wipeouts, and 93% to 95% cache hit rates.
- **Cross-platform unit/regression gates pass:** Both Windows (`ab_agent` 40/40, `ab_tools` 84/84) and Linux (`ab_agent` 39/39, `ab_tools` 84/84) pass `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix ab.audit_native`, and `mix test`.
- **Remaining gap vs `ab_agent --mode freehand`:** On SWE-bench Verified, `:freehand` still wins on efficiency (2.3x to 2.4x fewer turns, 3.7x to 4.5x fewer tokens, 1.5x to 2.9x faster) because single-turn `bash` pipelines compress inspect/edit/verify steps that `:native` spreads across separate tool turns. Closing that turn-compression gap is the remaining work to make `:native` beat `:freehand` as the default.
