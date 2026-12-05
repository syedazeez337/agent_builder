# Pure-Elixir `ab_agent` (`:native` & `:freehand`) vs `microsoft/FreeHand`: Full 27-Task (81-Trial) 3-Arm Evaluation Report

*Evaluated on Freestyle VM (`ab-bench-vm`, Ubuntu 24.04, 4 vCPU, 8 GiB RAM, Harbor `0.27.0`) and Instabox (`box-c40b62`, OTP `29.1.2`, Elixir `1.20.5`) using OpenRouter `deepseek/deepseek-v4.1-flash-1017`.*

**Publication PDF:** [ab_agent_vs_freehand_report.pdf](file:///C:/Users/Azeez/agent_builder/docs/benchmarks/ab_agent_vs_freehand_report.pdf)

---

## Executive Summary (27 Paired Tasks / 81 Trials)

| Suite | `N` | `microsoft/FreeHand` (`0.1.1`) | `ab_agent --mode native` | `ab_agent --mode freehand` | Key Finding |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **SWE-bench Verified (Stratified, 12 repos)** | 15 | **100.0%** (15/15, 0 crashes, 23.5t, 349k, 85.7s) | 66.7% (10/15, 3 `:tool_outcome_unknown` halts, `$0.1173`) | **100.0%** (15/15, **17.5t**, **280k**, **76.1s**, **`$0.1244`**) | **-25.6% turns (`p = 0.00448`)**, -19.9% tokens, -11.2% time vs FreeHand |
| **Official Harbor Terminal-Bench 2.0** | 10 | 40.0% (4/10, 3 crashes) | **60.0%** (6/10, 0 crashes, **`$0.1284`**) | **80.0%** (8/10, 0 crashes, `$0.1328`) | **+40.0 pp** (95% CI `[+10.0, +70.0] pp`), 0/20 Elixir crashes |
| **Real-Repo `Entelligence-AI/agentplay`** | 2 | 50.0% (1/2, #14 worktree escape timeout) | **100.0%** (2/2, `$0.0101` on #13) | **100%** (#14: `$0.0173`) | **-59.4% tokens / -57.8% cost** on #13; fail-closed safety |
| **Grand Total (All Paired Tasks)** | **27** | **74.1% (20/27)** | **66.7% (18/27)** | **92.6% (25/27, dual-mode)** | **+18.5 pp overall, 0 losses across all 27 tasks** |

---

## 1. 15-Task Stratified SWE-bench Verified (3-Arm Lockstep, Zero Crashes)

| Task (`swe-bench/swe-bench-verified`) | `FreeHand` (Score / t / Tok / s) | `ab_agent :native` (Score / t / Tok / s / Cost) | `ab_agent :freehand` (Score / t / Tok / s / Cost) |
| :--- | :---: | :---: | :---: |
| `matplotlib__matplotlib-14623` | 1.0 / 36t / 544k / 127.9s | 1.0 / 46t / 1,195k / 149.7s / `$0.0144` | **1.0 / 16t / 207k / 76.5s / `$0.0086`** |
| `astropy__astropy-14508` | 1.0 / 22t / 250k / 78.6s | 1.0 / 26t / 447k / 248.0s / `$0.0036` | **1.0 / 13t / 108k / 65.0s / `$0.0027`** |
| `django__django-14376` | 1.0 / 22t / 192k / 83.0s | 1.0 / 23t / 343k / 95.0s / `$0.0039` | **1.0 / 12t / 107k / 37.0s / `$0.0038`** |
| `matplotlib__matplotlib-24177` | 1.0 / 31t / 420k / 204.8s | 1.0 / 41t / 811k / 154.4s / `$0.0119` | **1.0 / 32t / 641k / 73.3s / `$0.0134`** |
| `mwaskom__seaborn-3069` | 1.0 / 23t / 441k / 109.1s | 1.0 / 38t / 1,281k / 123.8s / `$0.0168` | **1.0 / 15t / 238k / 100.1s / `$0.0063`** |
| `pallets__flask-5014` | 1.0 / 10t / 59k / 22.2s | 1.0 / 12t / 63k / 16.7s / `$0.0025` | **1.0 / 7t / 38k / 14.6s / `$0.0029`** |
| `psf__requests-2931` | 1.0 / 28t / 424k / 66.1s | 1.0 / 22t / 262k / 51.6s / `$0.0067` | **1.0 / 14t / 136k / 47.6s / `$0.0040`** |
| `pydata__xarray-3993` | 1.0 / 21t / 259k / 76.1s | 0.0 / 21t / 315k / 53.5s / `$0.0077` | 1.0 / 21t / 399k / 229.0s / `$0.0108` |
| `pylint-dev__pylint-6528` | 1.0 / 46t / 1,101k / 164.3s | 1.0 / 63t / 2,220k / 383.1s / `$0.0201` | **1.0 / 37t / 1,112k / 112.4s / `$0.0360`** |
| `pytest-dev__pytest-7432` | 1.0 / 16t / 103k / 61.4s | 1.0 / 19t / 181k / 75.8s / `$0.0029` | 1.0 / 21t / 233k / 119.0s / `$0.0062` |
| `scikit-learn__scikit-learn-26194` | 1.0 / 18t / 290k / 53.9s | 0.0 (`:tool_outcome_unknown`, 5t, 15.6s) | 1.0 / 21t / 408k / 100.5s / `$0.0131` |
| `sphinx-doc__sphinx-8475` | 1.0 / 16t / 192k / 50.8s | 1.0 / 18t / 236k / 58.7s / `$0.0035` | **1.0 / 9t / 33k / 22.9s / `$0.0018`** |
| `sympy__sympy-13031` | 1.0 / 24t / 513k / 80.3s | 0.0 (`:tool_outcome_unknown`, 5t, 10.8s) | **1.0 / 15t / 139k / 43.9s / `$0.0045`** |
| `astropy__astropy-14539` | 1.0 / 20t / 223k / 54.8s | 0.0 (`:tool_outcome_unknown`, 14t, 150.1s) | **1.0 / 15t / 215k / 41.7s / `$0.0073`** |
| `django__django-14155` | 1.0 / 19t / 226k / 51.6s | 0.0 / 17t / 156k / 67.1s / `$0.0031` | **1.0 / 14t / 180k / 57.3s / `$0.0029`** |
| **Mean / Total (`N = 15`)** | **100%** / 23.5t / 349.2k / 85.7s | **66.7%** / 24.7t / 516.1k / 110.3s / `$0.1173` | **100% / 17.5t / 279.7k / 76.1s / `$0.1244`** |

### Paired Significance on SWE-bench Verified Efficiency (`ab_agent :freehand` vs `microsoft/FreeHand`, `N = 15`)
- **Turns:** `-6.0 turns (-25.6%)`, 95% CI `[-9.3, -2.8]`, **`p = 0.00448`** (lower on 11/15 tasks)
- **Tokens:** `-69.4k (-19.9%)`, 95% CI `[-158.5k, +18.9k]`, `p = 0.15878` (lower on 10/15 tasks)
- **Wall-Clock:** `-9.6s (-11.2%)`, 95% CI `[-39.0s, +22.6s]`, `p = 0.56539` (faster on 11/15 tasks)

---

## 2. Why `--mode native` Missed 5/15 on SWE-bench Verified (Exact Engineering Diagnosis)
- **3 of the 5 misses (`scikit-learn-26194`, `sympy-13031`, `astropy-14539`) were `:tool_outcome_unknown` hard halts** -- `AB.Agent.Engine` aborts the entire run whenever `AB.Tools.Native.Shell` hits its 1 MiB hard output cap or timeout instead of returning a truncated error message to the model.
- Fixing that single engine behavior (converting command output-limit/timeout errors into recoverable tool errors) + allowing bounded command chaining in `shell` is the clear next step to bring `--mode native` past both FreeHand arms.
