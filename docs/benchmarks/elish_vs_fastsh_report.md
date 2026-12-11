# Bakeoff Scorecard: `elish` (Pure Erlang/Elixir) vs `fastsh 1.4.3` (Rust)

Date: 2026-12-11
Platform: Windows 11 (x86_64), Erlang/OTP 29.1.2, Elixir 1.20.5
Protocol: Identical stdio JSON-RPC 2.0 MCP sessions (`run`, `run_batch`, `session`), N=15 measured runs after warmup per case, correctness verified on every case.
Reproduce: `mix run --no-compile scripts/bakeoff_elish_vs_fastsh.exs`

## Result: `elish` 14 / 14 wins vs `fastsh 1.4.3`

| # | Case | `fastsh 1.4.3` p50 (p95) | `elish` p50 (p95) | Speedup | Winner |
| --- | --- | ---: | ---: | ---: | --- |
| 1 | `builtin_echo` | 0.82 ms (1.64) | 0.41 ms (0.61) | 2.00x | **elish** |
| 2 | `cat_file (warm)` | 1.54 ms (1.74) | 0.61 ms (0.61) | 2.50x | **elish** |
| 3 | `slice_multi` | 0.92 ms (1.13) | 0.51 ms (0.51) | 1.80x | **elish** |
| 4 | `outline_file` | 0.92 ms (1.13) | 0.61 ms (0.92) | 1.50x | **elish** |
| 5 | `diff_files` | 1.23 ms (1.33) | 0.41 ms (0.51) | 3.00x | **elish** |
| 6 | `fd_2500_files (warm)` | 4.40 ms (5.63) | 0.61 ms (0.82) | 7.17x | **elish** |
| 7 | `rg_2500_files (-c)` | 4.20 ms (5.43) | 0.92 ms (1.02) | 4.56x | **elish** |
| 8 | `log_60k_pipeline` | 13.21 ms (15.56) | 8.91 ms (11.47) | 1.48x | **elish** |
| 9 | `fd_xargs_wc_50` | 5.84 ms (9.22) | 1.13 ms (1.23) | 5.18x | **elish** |
| 10 | `jq_50_items` | 1.23 ms (1.54) | 0.41 ms (0.51) | 3.00x | **elish** |
| 11 | `fetch_distill (warm)` | 1.13 ms (1.23) | 0.41 ms (0.51) | 2.75x | **elish** |
| 12 | `external_git_ver` | 101.38 ms (110.69) | 79.97 ms (108.03) | 1.27x | **elish** |
| 13 | `run_batch_12_ops` | 10.14 ms (13.01) | 4.92 ms (6.35) | 2.06x | **elish** |
| 14 | `batch_dag_3stage` | 2.56 ms (3.48) | 0.82 ms (1.02) | 3.13x | **elish** |

## Architecture (Zero Duplication, Pure Erlang/Elixir)

- `AB.Tools.FileCache`: 64 MiB byte-budgeted ETS cache (`:atomics` tracking), singleflight directory-walk coalescing, and `:persistent_term` zero-copy tree/blob indexes invalidated atomically on every write.
- `AB.Tools.Elish` + `AB.Tools.Elish.Parser` + `AB.Tools.Elish.Builtins`: single pure-Elixir POSIX-subset parser, 38+ in-process builtins and streaming pipelines, 3-tier execution (in-process BEAM -> direct OTP `Port.open` with 80 ms orphan-pipe cutoff and tree reaping -> persistent `AB.Tools.PwshSession`), and parallel/DAG `run_batch`.
- `AB.Agent.Tools.FreehandExec` and `AB.Agent.Tools.PwshSession` delegate directly to `AB.Tools.Elish` and `AB.Tools.PwshSession` with zero duplicated builtin or session code.
- `AB.MCP.Elish` + `AB.MCP.Elish.Fetch` + `AB.MCP.Elish.SessionManager` + `mix ab.elish.mcp`: schema-compatible 3-tool MCP server (`run`, `run_batch`, `session`) reusing `AB.Tools.Elish`, `AB.HTTPC`, and `AB.Process`.

## 3-Way Real-Repo Shootout on 3 Hard `microsoft/markitdown` Issues (`#3000`, `#2817`, `#2569`)

Reproduce: `mix run --no-compile scripts/bakeoff_3way_hard_issues.exs`
All 3 backends executed the exact same 12-command workflow per issue (9 builtin/pipeline steps + `git status` + `git log` + `.venv/Scripts/python.exe` AST verification = 36 commands per backend) through `AB.Agent.Tools.FreehandExec.call/3` with an active credential in `Context` (secret redaction active, 0 errors across all 108 calls):

| Issue | `:elish` (first-class, default) | `:elish_mcp` (MCP option) | `:fastsh` (Rust 1.4.3, optional) | `:elish` vs `:fastsh` |
| --- | ---: | ---: | ---: | ---: |
| `#3000` (DOCX math underbars/groupchr) | **224.56 ms** (tools 67.89 ms) | 365.36 ms (tools 157.80 ms) | 354.30 ms (tools 129.43 ms) | **1.58x total / 1.91x tools** |
| `#2817` (PPTX hidden slides) | **167.63 ms** (tools 32.67 ms) | 289.49 ms (tools 110.59 ms) | 375.09 ms (tools 210.23 ms) | **2.24x total / 3.85x tools** |
| `#2569` (PPTX unrecognized `shape_type`) | **152.27 ms** (tools 26.01 ms) | 318.77 ms (tools 111.10 ms) | 465.72 ms (tools 135.99 ms) | **3.06x total / 5.23x tools** |
| **Combined (36 commands)** | **544.46 ms** (tools 126.57 ms) | **973.62 ms** (tools 379.50 ms) | **1,195.11 ms** (tools 391.06 ms) | **2.20x total / 3.09x tools** |

- `:elish` (first-class in-process) is **2.20x faster end-to-end** (and **3.09x faster on tools**) than `fastsh 1.4.3`, and **1.79x faster** than `:elish_mcp` (avoiding stdio JSON-RPC IPC).
- `:elish_mcp` is **1.23x faster end-to-end** than `fastsh 1.4.3` over the same `AB.Agent.MCPBridge` stdio path.

## Linux Cross-OS Gains (`box-c40b62`, Ubuntu 24.04 `abtest`, OTP 29.1.2 / Elixir 1.20.5)

Reproduce: `mix run --no-compile scripts/bakeoff_linux_elish_vs_bash.exs`
All Linux tests passed (`ab_tools` 6/6, `ab_mcp` 2/2, `ab_agent` 2/2, `mix compile --warnings-as-errors`, `mix ab.audit_native`).

| # | Case | Stock Linux `bash -lc` (p50) | `:elish_mcp` (p50) | `:elish` first-class (p50) | `:elish` vs `bash -lc` |
| --- | --- | ---: | ---: | ---: | ---: |
| 1 | `echo_builtin` | 66.24 ms | 1.95 ms (34.0x) | **0.01 ms** | **>6,000x** |
| 2 | `cat_file` | 66.59 ms | 1.60 ms (41.6x) | **0.01 ms** | **>6,000x** |
| 3 | `diff_files` | 65.04 ms | 1.70 ms (38.3x) | **0.03 ms** | **>2,000x** |
| 4 | `find_2500_files` | 71.10 ms | 1.81 ms (39.3x) | **0.04 ms** | **>1,700x** |
| 5 | `grep_2500_files` | 80.83 ms | 1.74 ms (46.6x) | **0.14 ms** | **557.4x** |
| 6 | `log_60k_pipeline` | 131.90 ms | 2.72 ms (48.5x) | **1.64 ms** | **80.6x** |
| 7 | `xargs_wc_50` | 174.59 ms | 3.49 ms (50.0x) | **0.20 ms** | **881.8x** |
| 8 | `external_git_ver` | 102.58 ms | 1.73 ms (59.3x) | **0.53 ms** | **193.9x** |
| **Sum of p50s** | **8 cases** | **758.87 ms** | **16.74 ms (45.3x)** | **2.60 ms** | **292.0x** |

- `elish run_batch` (12 mixed ops including real `git --version`) on Linux: **1.71 ms** total.
