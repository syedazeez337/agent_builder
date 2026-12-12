# 3-Way Live Competition: 4 New `microsoft/markitdown` Issues on Windows + Linux (`box-c40b62`)

Date: 2026-12-12
Model: `deepseek/deepseek-v4.1-flash-1017` via OpenRouter
Issues (`tmp/bakeoff_4issues/issues_4.json`):
- `#3032`: Provide an opt-in DOCX review view for tracked insertions and deletions
- `#3025`: Support FLAC metadata extraction in the local AudioConverter
- `#3011`: PPTX chart conversion drops the percentage format from data labels
- `#3010`: HTML ordered lists drop empty items and shift numbering

Settings: `timeout_ms: 420_000`, `check_timeout_ms: 120_000`, `concurrency: 2` per host, 3 s cooldown between competitors, identical `check_markitdown.py` pytest suite.

## Summary Scorecard (24 Live Runs Total)

### Linux (`box-c40b62`, Ubuntu 24.04 `abtest`) — 12 Runs

| Competitor | Resolved (diff + check) | Check Passed | Produced Diff | p50 Wall | Total Wall | Tool Errors | Cache Hit | Total Cost |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`ms_freehand`** (independent) | **4 / 4** | 4 / 4 | 4 / 4 | 88.9 s | **226.6 s** | 0 | 90.9% | **$0.0315** |
| **`ab_freehand` + `elish`** | **2 / 4** (3/4 check!) | 3 / 4 | 4 / 4 | 94.7 s | 289.9 s | 8 | **98.9%** | $0.0481 |
| **`ab_native`** | 0 / 4 | 0 / 4 | 3 / 4 | 84.8 s | 245.5 s | 21 | 96.8% | $0.0526 |

- On `#3032`, `ab_freehand + elish` produced the exact same 4-file passing diff (`+146/-5`, `check=true`) as `ms_freehand`, only missing "resolved" because it hit the 48-turn cap (`:turn_budget`) before its final wrap-up message.

### Windows (Native, No WSL, No `freehand.exe`) — 12 Runs

| Competitor | Resolved (diff + check) | Check Passed | Produced Diff | p50 Wall | Total Wall | Tool Errors | Cache Hit | Total Cost | Notes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| **`ab_freehand` + `elish`** | 0 / 4 | **3 / 4** | 1 / 4 | 280.5 s | 816.6 s | **4** (0 unknown) | 96.7% | $0.0236 | 3/4 completed cleanly; `#3010` hit LF/CRLF rewrite (`+873/-644`) |
| **`ab_native`** | 0 / 4 | 0 / 4 | **4 / 4** | **171.1 s** | **471.8 s** | 16 | **97.6%** | $0.0826 | All 4/4 hit 48-turn cap (`:turn_budget`) |
| **`ab_freehand` + `fastsh 1.4.3`** | 0 / 4 | 2 / 4 | 0 / 4 | 174.9 s | 572.9 s | 5 (**4 unknown**) | 95.0% | $0.0159 | All 4/4 halted on `:tool_outcome_unknown` (30 s MCPBridge timeout on `pytest`) |
| **`ms_freehand`** | N/A | N/A | N/A | N/A | N/A | N/A | N/A | N/A | Refuses to run natively on Windows (requires POSIX bash / WSL2) |

## Key Findings

1. **`ab_freehand + elish` beats `ab_native` cleanly on Linux** (2/4 resolved and 3/4 check-passing vs 0/4; 98.9% vs 96.8% cache hit; 8 vs 21 tool errors; lower cost).
2. **`ab_freehand + elish` beats `ab_freehand + fastsh 1.4.3` on Windows reliability** (0 `:tool_outcome_unknown` across 90 tool calls vs 4/4 fatal `:tool_outcome_unknown` halts on `fastsh 1.4.3` over `MCPBridge`).
3. **Why `ms_freehand` won 4/4 on Linux (and how to close the gap):**
   - `ms_freehand` finished in **17–28 turns**, while `ab_native` hit the **48-turn cap** on 7/8 runs across both OSes and `ab_freehand` hit it on 2/4 Linux runs (including `#3032`, which already passed `check=true`).
   - On Windows, `:freehand` needs POSIX heredoc/file-edit support in `elish` plus LF/CRLF preservation (`#152`) so models can edit Python files cleanly without PowerShell quoting or CRLF diffs.
   - `MCPBridge` needs per-call `timeout_ms` propagation instead of a hard 30 s default when `fastsh` runs `pytest`.


## Post-Fix Verification (Windows Native, Branch `fix/unhobble-hard-limits`)

After auditing the v1 traces and fixing all 7 fundamental hard-limit and reliability flaws:

1. Raised default `max_turns` from 48 to 200 (ceiling 10,000), `max_tokens` to 20,000,000 (accounting for cached tokens), `wall_ms` to 1,800,000, and removed hardcoded `max_turns: 48` in `AB.Factory.Experiment` and `AB.Web.Console.Hub`.
2. Added a graceful `BUDGET LOW` wrap-up warning in `AB.Agent.Engine.turn_meter/2` when turns, wall time, tokens, or cost approach their limit.
3. Propagated per-call `timeout_ms` (with IPC grace window) through `AB.Agent.MCPBridge`, raised default call timeout to 120 s, and converted MCP timeouts into recoverable `command_timeout` errors with clean stdio server recycling instead of fatal `:tool_outcome_unknown` holds.
4. Raised `AB.Agent.Tools.Write` (`write_file`) from 1,500 bytes to 2 MiB with automatic parent-dir creation and LF/CRLF preservation, defaulted `create_file` to `create_parents: true`, fixed `Engine.describe_schema_errors/2` registry lookup, and made `:enoent` errors tool-aware.
5. Handled explicit `exit N` cleanly in `AB.Tools.PwshSession` (returning collected output and `exit_code` instead of `:session_crashed`) and returned structured `command_timeout` payloads from `AB.Tools.Elish` Tier-2 direct ports.
6. Added native pure-Elixir POSIX heredoc (`cat << 'EOF' > file`) and line-ending-preserving redirects to `AB.Tools.Elish`.
7. Enabled `:low` base reasoning effort in `AB.Agent.Cascade` for OpenRouter targets and added explicit worktree-isolation instructions in `AB.Factory.Experiment`.

### Before vs After (Windows Native, Same 4 Issues, Same Model)

| Competitor | v1 Resolved | v2 Resolved | v1 Check Passed | v2 Check Passed | v1 Cost | v2 Cost | Key Change |
|---|---:|---:|---:|---:|---:|---:|---|
| **`ab_freehand_elish`** | 0/4 | **4/4 (100%)** | 3/4 | **4/4** | $0.0236 | $0.0907 | Zero `:session_crashed`, zero `diff=0`, 4/4 full pytest green |
| **`ab_native`** | 0/4 | **3/4 (75%)** | 0/4 | **4/4** | $0.0826 | **$0.0517** | 4/4 checks passed; `#3025`/`#3011`/`#3010` solved in 18-25 turns (down from 48); `#3032` passed checks (`+359/-3`) and exposed cached-token accounting (fixed to 20M) |
| **`ab_freehand_fastsh`** | 0/4 | **1/4** | 2/4 | 1/4 | $0.0159 | $0.0507 | Zero `:tool_outcome_unknown` halts (down from 4/4) |
