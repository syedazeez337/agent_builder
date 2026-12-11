# Run log

The working log for agent_builder. Read this first in every new session, then the Timeline in `README.md` for the short status (`docs/status/2026-11-23-checklist.md` is a historical snapshot). Add a dated entry at the top of "Sessions" at the end of every session. Keep the "Current state" and "How to resume" sections true; replace them rather than append.

## Current state (2026-12-11; Milestones 1, 2, 3, and 4 CLOSED on `main`; `elish` first-class cross-OS shell and Windows fastsh-parity complete on `feat/windows-fastsh-parity`)

**Milestone 1 (`M1 One issue end to end`, 20/20)**, **Milestone 2 (`Watch and connect`, PR #119)**, **Milestone 3 (`Teams`, Rung 18 `ab_team`)**, and **Milestone 4 (`Native code explorer`, PR #129, 13/13)** are all complete.

**`elish` first-class cross-OS shell & Windows fastsh-parity track complete on branch `feat/windows-fastsh-parity` (pending PR, 3-OS CI, and merge to `main`):**
- Closed GitHub issues `#53`, `#70`, `#150`, `#153`, `#154`, `#155`, `#156`, `#157`, and `#158` in 100% pure Erlang/Elixir plus built-in PowerShell/.NET APIs (`mix ab.audit_native` clean).
- Shipped unified zero-duplication `AB.Tools.Elish` (`Parser`, 38+ pure-BEAM `Builtins` and streaming pipelines, 3-tier execution: in-process BEAM -> direct OTP `Port.open` with 80 ms orphan-pipe cutoff -> persistent `AB.Tools.PwshSession` / Unix shell, plus parallel/DAG `run_batch`), upgraded `AB.Tools.FileCache` (64 MiB `:atomics` byte budget, singleflight dir walks, zero-copy `:persistent_term` tree/blob indexes), centralized `AB.Tools.Redact` `:binary.match/2` prefix fast-reject, and standalone 3-tool `AB.MCP.Elish` server (`mix ab.elish.mcp`, `Fetch` distiller, `SessionManager`).
- Wired `:elish` as the first-class default in `AB.Agent.Tools.FreehandExec` across Windows, macOS, and Linux, with `:elish_mcp` (`AB.Agent.MCPBridge.elish_spec/1`) as the built-in MCP option and `:fastsh` (`AB.Agent.MCPBridge.fastsh_spec/1`) as an optional external backend.
- **Verified gains (`docs/benchmarks/elish_vs_fastsh_report.md`):**
  - **Windows same-wire MCP duel vs `fastsh 1.4.3`:** `elish` won **14/14** cases (1.27x to 7.17x faster, including `fd` 2,500 files at 0.61 ms vs 4.40 ms and `rg -c` 2,500 files at 0.92 ms vs 4.20 ms).
  - **3-way hard-issue shootout (`microsoft/markitdown` `#3000`, `#2817`, `#2569`, 36 real commands/backend, 0 errors):** `:elish` 544.46 ms (tools 126.57 ms) vs `:elish_mcp` 973.62 ms vs `fastsh 1.4.3` 1,195.11 ms (`:elish` 2.20x faster end-to-end / 3.09x faster on tools).
  - **Linux (`box-c40b62` Ubuntu 24.04 `abtest`, 8 cases):** `:elish` 2.60 ms vs `:elish_mcp` 16.74 ms vs stock Linux `bash -lc` 758.87 ms (**292.0x faster** native, **45.3x faster** over MCP; `run_batch` 12 ops incl. `git --version` in 1.71 ms).

**Active milestones:** **Milestone 7 (`Hardening, speed and simplification`, including `#130` Explorer & Visualizations UI revamp, `#70` Unix persistent process host, `#80` perf tracking, `#152` Windows LF/CRLF)**, **Milestone 5 (`#123` to `#125`)**, and **Milestone 8 (`Formal verification (Lean 4 / Lynx)`, `#104` to `#110`)**.

**Real-project trial (`Entelligence-AI/agentplay` Issue #76) completed on `box-c40b62`:**
- `mix ab.agent run` with OpenRouter `deepseek/deepseek-v4.1-flash-1017` autonomously fixed `python/src/agentplay/builder.py` (+119/-23 lines) on `box-c40b62:/data/home/ab/agentplay` (`fix/issue-76`); all 3 Issue #76 repro cases and full `pytest` passed (`1715 passed, 3 skipped`).
- All 9 real-world issues discovered during the trial (`#92` to `#100`) were fixed, Claude-reviewed, verified on 3-OS CI, and squash-merged to `main` in PR #101 (`703f60e`).

The repository is public since 2026-11-29; a full-history scan found no real secrets.

### Merged on `main`

| Rung | Issue | PR | App |
| --- | --- | --- | --- |
| 0 Skeleton, CI, native audit | #1 | #30 | `ab_policy` |
| 1 Platform layer | #2 | #32 | `ab_platform` |
| 2 Process runner | #3 | #40 | `ab_process` |
| 3 Data and contracts | #4 | #38 | `ab_data` |
| 4 Journal | #5 | #48, #51 | `ab_journal` |
| 5 Observability and test harness | #6 | #36 | `ab_observe` |
| 6 HTTP client | #7 | #55 | `ab_httpc` |
| 7 Model provider (numes.ai, crowllm, failover) | #8 | #59 | `ab_provider` |
| 8 Tools and security (contract + native tools) | #9 | #61, #89 | `ab_tools` |
| 9 Workspace | #10 | #54 | `ab_workspace` |
| 10 Native agent engine | #11 | #62 | `ab_agent` |
| 11 Harness plugins | #12 | #86 | `ab_harness` |
| 12 Forge adapter | #13 | #64 | `ab_forge` |
| 13 Minimal factory | #14, #82 | #81, #90 | `ab_factory` |
| 14 HTTP server | #15 | #119 | `ab_http` |
| 15 UI shell and component kit | #16 | #119 | `ab_web` |
| 16 Factory console | #17 | #119 | `ab_web` |
| 17 MCP | #18 | #119 | `ab_mcp` |
| 18 Team runtime | #19 | M3 PR | `ab_team` |
| 19 Explorer benchmark | #20, #42 | #43, #129 | `ab_bench` |
| 20 Code index + Hoard + MCP tools | #21, #126 | #129 | `ab_index` |
| 21 Syntax highlighting and source model | #22 | #129 | `ab_source` |
| 22 Graph layout engine | #23 | #37 | `ab_graph` |
| 23 Explorer browser, components, walkthroughs | #24, #127 | #129 | `ab_web` |
| 24 Explorer visualizations | #25 | #129 | `ab_web` |
| 25 Summaries and embeddings | #26 | #129 | `ab_summary` |
| 26 Language-server plugins | #27 | #129 | `ab_lsp` |
| 27 Desktop shell | #28 | #129 | `ab_desktop` |

Also merged: #46, #47, #49, #52 (process and docs), #58 (ab_bench flakes), #60 (ADR 0003, proposed), #87 (Milestone 7 Phases 1 to 4), #101 (real-repo fixes), #102 (platform consolidation), #103 (Lynx Lean 4 formal verification), #111 (P0/P1 hardening).

### Next

1. **Explorer & Visualizations UI revamp (`#130`, Milestone 7, high priority):** Redesign `/explorer` and `/explorer/visualizations` to IDE-grade quality under `<.app_shell>` and `tokens.css` (including the working-tree `put_root_layout` fix, Windows `/_auth` browser launch fix, `mix ab.explorer [path]`, `mix ab.mcp.stdio --repo [path]`, and mandatory real-browser screenshot verification).
2. **Agentic Engineering Patterns audit (`#121` to `#125`, `#128`):** Tracked in `docs/research/agentic-engineering-patterns-audit.md` across Milestone 7 (`#121` read-only subagents, `#122` prefix-cache stability, `#128` TDD/git-bisect/self-teaching `--help`) and Milestone 5 (`#123` Showboat proof-of-work, `#124` vision + live manual testing, `#125` compound retrospective loop).
3. **Milestone 8 (`Formal verification (Lean 4 / Lynx)`, `#104` to `#110`):**
   - `#110`: complete `AB.Factory.Gate` law coverage (`apps/ab_factory/laws/gate_laws_test.exs`).
   - `#104`: prove `AB.Tools.Policy` fail-closed authorization (`apps/ab_tools/laws/`).
   - `#105`: prove `AB.Platform.Path` containment and `case_key/2` invariants.
   - `#106` to `#109`: `AB.Journal` effect transitions, `AB.Agent.Engine` budgets, BEAM mailbox cleanliness (`start_registry/2`, `Gateway.wait_ms/1`), and `AB.HTTPC.SSE.Parser` chunk-split invariance.
   - Guide: `docs/guide/lean-verification.md`. Lean 4.36.0 (`elan`) is already installed in `abtest` on `box-c40b62`.
4. **Milestone 7 (`Hardening, speed and simplification`, parallel):**
   - **Merge `feat/windows-fastsh-parity` (`#53`, `#150`, `#153`, `#154`, `#155`):** Open PR, run 3-OS CI (Windows, macOS, Linux), complete cross-family review, and squash-merge to `main`.
   - **Unix persistent process host (`#70`) and Windows LF/CRLF (`#152`):** Apply the `WinDaemon` persistent-host pattern to Unix (if needed beyond fast `fork`/`exec`) and address LF/CRLF diff handling on Windows.
   - **Hard-kill chaos + remaining P1 audit items:** `AB.Journal.Disk.Writer` 32 MB repair inside 16 MB heap + zero-filled tail recovery, `ab_agent` 2 KB crash-replay truncation, and `ab_httpc` SSE sub-binary `:binary.copy/1`.
   - **Remaining B4 state machines (`#83`), Tier 2 simplification (`#84`), perf stories (`#68`, `#71` to `#80`), and property tests (`#85`).**
   - **Pre-existing test flake:** `AB.Tools.Native.HashlineTest` line 7 uses `string(:printable)` which can occasionally generate `"\n"`.
5. **Milestones 3 and 6:** Rung 18 (team runtime) and Rung 28 (packaging and release).
6. **Workflow tip:** Work on the next PR in a parallel worktree while 3-OS CI (~25 to 35 min on Windows) runs instead of waiting idle. Never delete `box-c40b62`.

### Provider setup (owner)

Keys live in the owner's local PowerShell SecretStore (`LocalStore`: `NUMES_API_KEY`, `CROWLLM_API_KEY`, `OPENROUTER_API_KEY`) and are loaded into env vars for one window only. On `box-c40b62`, `NUMES_API_KEY` (`api.numes.ai`) and `OPENROUTER_API_KEY` (`openrouter.ai`) are configured as Instabox org Secrets (org `org_514f27434545416e81016ef9d74f8216`) with `instabox-proxy.crt` installed in `abtest`. Models:
- **OpenRouter (primary driver):** `deepseek/deepseek-v4.1-flash-1017` (`https://openrouter.ai/api/v1/chat/completions`, live-verified in `abtest`).
- **Numes (free tier):** `deepseek/deepseek-v4.1-flash:free` (works for short runs; 10 RPM HTTP 429 limit and mid-stream drops on longer context).
- **CrowLLM:** `deepseek-v4-flash-0731:free` (valid id; 429 and slow at the time; returns 503 for unknown model id).
- **OpenCode (installed in `abtest`):** `opencode 1.19.5` at `/usr/local/bin/opencode` with built-in free models (`opencode/big-pickle`, etc.).

### Known issues

- `docs/architecture/` (overview PNG and SVG) is untracked and of unknown origin. Ask the owner.
## Roles and rules (owner decisions)

- **Claude** (Claude Code) is the orchestrator and integrator, and the only one who pushes and merges. Since 2026-11-23 evening (owner): Claude edits no product code at all, not even format fixes. It runs every native check and Linux run, routes exact failures to the building engine, sends each change to the other engine for review, takes backup refs and keeps this runlog.
- **Neon** (agy, `gemini-4-neon-medium`) and **Codex** (`gpt-6.2-sol`, medium effort) both build, one lane each, since 2026-11-28 (owner). Each reviews the other's work.
- Every change gets a review from a different model family than its author: Neon reviews Codex's changes and Codex reviews Neon's. Claude's own process and docs changes go to either. If one engine is unavailable, Claude reviews the other's work.
- At most two review rounds per change, under the rubric in `scripts/review-rung.ps1`; after round 2 any remaining Blockers go to the owner.
- At most three rungs in flight. One worktree and branch per rung (`rung/NN-name`). One PR per rung, linked to its issue (issue number = rung + 1).
- Merge gate: CI green on Windows, macOS and Linux; native-code audit green; cross-family review addressed; integrator review passed.
- Pure Erlang/Elixir. No NIFs, no Rust, no WSL or Docker for the product. `docs/principles/beam-robustness.md` is binding.
- No `Co-Authored-By` trailers. No em dashes or emojis in prose.
- Never push, merge, rebase shared branches, or change git config without owner/integrator action. Commit each rung cleanly on its own branch using `git commit -F <temp_file>` (delete temp file afterward).

## How to resume

1. Read this file and `docs/plan/parallel.md` (working model and review rules). Milestones 1, 2, 3, and 4 are closed on `main`. Branch `feat/windows-fastsh-parity` (`3724154` + this runlog commit) holds the completed Windows fastsh-parity work (`#53`, `#150`, `#153`, `#154`, `#155`) ready for PR, 3-OS CI, and merge. A local gitignored E2E testbed is staged in `tmp/e2e_heavy_3/` (`microsoft/markitdown @ 06dd724d5e`, `.venv`, `issues_heavy_3.json`, `run_e2e_3_issues.exs`). Next major tracks: merge `feat/windows-fastsh-parity`, `#130` (Explorer and Visualizations UI revamp), `#70` / `#152`, Agentic Engineering Patterns follow-ups (`#123` to `#125`), and Milestone 8 (`#104` to `#110`).
2. Per change: builder round (`build-rung.ps1 -Engine neon|codex`, `-Continue` when the conversation is on the current account, else `-Task`), then integrator checks (Windows `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix ab.audit_native`, app tests x3, and Linux x3 on `box-c40b62` with orphan checks), then a review by the other engine (`review-rung.ps1 -Engine <other>`; Codex gets the prompt on stdin, Neon gets it as an `agy -p` argument, so keep Neon's `-Context` short). Round 1 is a full review; after fixes, round 2 is `-Round 2 -PriorReview <round-1 file>`. If Blockers remain after round 2, stop and ask the owner.
3. Merge: commit on the rung branch with `git commit -F <file>` (no `Co-Authored-By`), push with the token header, open or update the PR (`Closes #<rung+1>` only on the PR that completes the rung; an interface-only PR uses `Refs #<rung+1>`), wait for CI with a background `gh run watch <id> --interval 30 --exit-status`, then `gh pr merge N --squash --match-head-commit <sha>`. Pull `main`, delete the remote and local branch, remove the worktree.
4. Update this runlog at the end of every session. After every merge, and whenever a rung starts, update the Timeline section in `README.md` (owner request, 2026-11-28): it tracks features and functionality in delivery order with a status for each step, not dates. Never run two `instabox` test runs at once. Never delete `box-c40b62`.

## Tools and commands

### Builders and reviewers

- Build or fix: `./scripts/build-rung.ps1 -Rung N -Name name -Engine neon|codex [-Task "<job>"] [-Continue "<follow-up>"]`
  - `-Task` starts a fresh session with a specific job.
  - `-Continue` resumes the saved conversation (`.worktrees/_logs/<slug>.neon-conversation` or `.codex-thread`).
  - Neon conversations from the first account may not resume; use `-Task` for those.
- Review (read-only): `./scripts/review-rung.ps1 -Rung N -Name name -Engine neon|codex [-Context "<notes>"]`. Neon runs in `--mode plan` and Codex with `-s read-only`. The output goes to `.worktrees/_logs/<slug>-review-<engine>-<stamp>.md`.
- Logs: `.worktrees/_logs/<slug>-<engine>-<stamp>.{jsonl,err,report.md}`. An empty `report.md` together with an `.err` usually means a denied tool or a quota error. Read the `.err` and the last line of the `.jsonl`.

### Headless agy limits (learned the hard way)

- Sonnet 5.5 in agy probed with `run_command "echo no"` on its first turn and was ended by the denial (2026-11-23). `build-rung.ps1` now names the allowed agy tools (`view_file`, `list_dir`, `find_by_name`, `grep_search`, `replace_file_content`, `multi_replace_file_content`, `write_to_file`) and forbids `run_command` even as a probe.

- One denied shell command ends Neon's turn with nothing reported. `build-rung.ps1` tells it never to run commands. Allow-rules in `--settings` match only exact command strings or `*`, so scoped rules like `command(mix)` do not work. Do not use `--dangerously-skip-permissions`.
- Neon cannot read files outside its worktree. Copy review files into `apps/<app>/tmp/` (gitignored) and pass that path.
- Neon writes code blind. Expect format, compile and test failures, and send the full `mix check` output back with `-Continue`.
- Neon has more than once reported fixes it had not made. Always verify, usually with a confirming review by the other engine.
- Quota: the first account was exhausted on 2026-11-22. The second reached its "Individual quota" at about 11:30 on 2026-11-23, resetting about 126 hours later (around 2026-11-28 17:35). Login lives in Windows Credential Manager under `gemini:antigravity`. Two accounts at once would need a second Windows user (untested).

### Codex limits

- Its sandbox cannot open native ports (`Port.open` returns `:einval`), so it cannot run the `windows_native_port` tests or most `ab_process` tests. Claude must run them natively.
- It cannot reach GitHub issues through its proxy and uses the local ladder instead.

### Git and GitHub on this machine

- The Bash tool is broken (Git for Windows has no `bash.exe`), so use PowerShell.
- `git push` has no credential helper. Push with a token header set only for that process:
  `$tok = gh auth token; $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$tok")); $env:GIT_CONFIG_COUNT='1'; $env:GIT_CONFIG_KEY_0='http.https://github.com/.extraheader'; $env:GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $b64"; git push ...; Remove-Item Env:GIT_CONFIG_COUNT,Env:GIT_CONFIG_KEY_0,Env:GIT_CONFIG_VALUE_0`
  The same applies to `git pull`.
- Merge: `gh pr merge N --squash --match-head-commit <full 40-char sha>`. Confirm `gh pr view N --json state` says `MERGED` before deleting the branch.
- Commit messages: write the message to a temp file and use `git commit -F <file>`. A here-string piped to `-F -` does not work in this shell.
- Removing a worktree can fail with "Filename too long". Use `Remove-Item -LiteralPath '\\?\C:\...\.worktrees\<slug>' -Recurse -Force`, then `git worktree prune`. A hung agy process can also lock the folder.
- CI test counts: `gh run view <id> --log | Select-String 'Result:'`. A fast macOS job is normal.

### Linux testbed (instabox)

- The box is `box-c40b62`, the owner's permanent testbed. Never delete it.
- CLI: `$env:LOCALAPPDATA\Programs\instabox\instabox.exe`. Add it to `PATH` for each command.
- The box runs Debian 13, and the elixir-lang installer has no prebuilt OTP for Debian. Tests therefore run in an Ubuntu 24.04 Docker container named `abtest`, with `/data/home/ab` mounted at `/ab`. It matches CI's `ubuntu-latest`.
  - OTP 29.1.2 and Elixir 1.20.5 are installed in the container's `/root/.elixir-install`.
  - `docker restart abtest` keeps the install and clears leaked processes. Do it before every run.
- Run a worktree's tests:
  1. Commit, or use `--all` for untracked files.
  2. From inside the worktree: `instabox push box-c40b62 . /data/home/ab/<slug> --all`
  3. `instabox exec --background box-c40b62 -- 'bash /data/home/ab/box-test.sh <slug> <mix test args> > /data/home/ab/t.log 2>&1'`
  4. `instabox jobs wait box-c40b62 <job> --timeout 9m`
  5. `instabox exec box-c40b62 -- 'grep -E "^\s+[0-9]+\) test|left:|right:|Result:" /data/home/ab/t.log'`
- `box-test.sh` sets `MIX_ENV=test LANG=C.UTF-8 LC_ALL=C.UTF-8`. Without UTF-8, every child `elixir` prints a latin1 warning that breaks the process tests.
- Old `_build` and `deps` in `/data/home/ab/<slug>` are owned by root from the container. `rm` from the box user fails; push over them instead, or delete them from inside the container.
- macOS is only available through GitHub Actions. Push the branch and open a draft PR.

## Sessions

### 2026-12-11 (`elish` first-class cross-OS shell, 3-tool MCP server, 14/14 bakeoff sweep vs `fastsh 1.4.3`, and 292x Linux speedup; closed #70, #156, #157, #158)

- **Branch:** `feat/windows-fastsh-parity` (ready for PR, 3-OS CI, and merge to `main`).
- **Zero-duplication `elish` architecture:**
  - Upgraded `AB.Tools.FileCache` to a 64 MiB byte-budgeted ETS cache (16,384 entries, `:atomics` tracking), singleflight directory-walk coalescing (`fetch_dir/3`), and zero-copy `:persistent_term` tree and blob indexes invalidated atomically on every write.
  - Built `AB.Tools.Elish` (`Parser`, 38+ pure-BEAM `Builtins` and streaming pipelines, 3-tier execution with direct OTP `Port.open` + 80 ms orphan-pipe cutoff + tree reaping, and parallel/DAG `run_batch`), moved `PwshSession` into `ab_tools` (`AB.Tools.PwshSession`, keeping `AB.Agent.Tools.PwshSession` as a delegate), centralized `:binary.match/2` token-prefix fast-reject in `AB.Tools.Redact`, and tightened Windows helper pipe-hang cutoff from 250 ms to 100 ms.
  - Built standalone 3-tool `AB.MCP.Elish` (`run`, `run_batch`, `session`), `AB.MCP.Elish.Fetch` (HTML distiller over `AB.HTTPC` + ETS cache), `AB.MCP.Elish.SessionManager` (over `AB.Process` with `wait_for` regex and `port:<N>` checks), and `mix ab.elish.mcp`; switched `AB.MCP.Server.Stdio` to `IO.binread(:stdio, :line)`.
  - Wired `:elish` as the first-class cross-OS default in `AB.Agent.Tools.FreehandExec` and `AB.Agent.Options` / `AB.Agent.Engine`, with `:elish_mcp` (`AB.Agent.MCPBridge.elish_spec/1`) as the MCP option and `:fastsh` (`AB.Agent.MCPBridge.fastsh_spec/1`) as an optional external backend.
- **Verification & benchmarks (`docs/benchmarks/elish_vs_fastsh_report.md`):**
  - Windows: `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix ab.audit_native`, `elish_test.exs` (6/6), `shell_test.exs` (11/11), `ab_mcp` (10/10), `ab_agent` (57/57) passed.
  - Windows same-wire MCP duel (`scripts/bakeoff_elish_vs_fastsh.exs`): `elish` won **14/14** vs `fastsh 1.4.3` (1.27x to 7.17x faster).
  - Windows 3-way hard-issue shootout (`scripts/bakeoff_3way_hard_issues.exs` on `microsoft/markitdown` `#3000`, `#2817`, `#2569`, 36 commands/backend, 0 errors): `:elish` 544.46 ms (tools 126.57 ms) vs `:elish_mcp` 973.62 ms vs `fastsh 1.4.3` 1,195.11 ms (**2.20x faster end-to-end / 3.09x faster on tools**).
  - Linux (`box-c40b62` Ubuntu 24.04 `abtest`, `scripts/bakeoff_linux_elish_vs_bash.exs`): all 26 apps compiled cleanly with `--warnings-as-errors`, `mix ab.audit_native` and all `elish` tests passed, and `:elish` achieved **292.0x** speedup over stock Linux `bash -lc` (2.60 ms vs 758.87 ms; `:elish_mcp` 45.3x faster at 16.74 ms; `run_batch` 12 ops in 1.71 ms). `box-c40b62` paused cleanly.
- **Issues closed:** `#70`, `#156`, `#157`, `#158`. Progress posted on `#80`.

### 2026-12-10 (Windows fastsh parity: WinDaemon, PwshSession, pure-BEAM ab_tools fast path, AB.MCP bridge; closed #53, #150, #153, #154, #155)

- **Branch:** `feat/windows-fastsh-parity` (commits `d8d331d` and `3724154`, not yet pushed or merged to `main`).
- **Analyzed `QwinkleTee/fastsh` against Windows bottlenecks:** Identified that Windows per-command overhead came from spawning fresh `powershell.exe` hosts (~700 ms each), uncached NTFS path canonicalization, sequential directory walks, and missing Job Object reaping on timeout/cancel. Filed `#154` and `#155`, updated `#53`, `#70`, `#80`, and `#153`.
- **Commit `d8d331d` (`perf(windows): ship pure-BEAM fastsh parity across ab_process, ab_tools, and ab_agent (#150, #153, #154, #155)`):**
  - `#150`: Added nested child-only `KILL_ON_JOB_CLOSE` Job Object + `TerminateJobObject` (<10 ms kill) and 250 ms post-exit pipe-hang guard in `apps/ab_process/priv/process.ps1`; pre-launch error classification and cleanup margin in `apps/ab_tools/lib/ab/tools/native/shell.ex`; exhausted deadline mapping to `:deadline` in `apps/ab_agent/lib/ab/agent/engine.ex`.
  - `#153`: Added `pwsh.exe` 7+ support (`AssemblyBuilder.DefineDynamicAssembly` on `.NET Core`) in `process.ps1` and `AB.Process.Transport`; added supervised `AB.Process.WarmPool`; added persistent `:gen_statem` `AB.Agent.Tools.PwshSession` and builtin fast path in `AB.Agent.Tools.FreehandExec`.
  - `#154`: Added pure-BEAM fast path in `apps/ab_tools` (`gitignore.ex`, `digest.ex`, `outline.ex`, `diff.ex`, ETS redacted-text + TTL stat cache in `file_cache.ex`, ETS path canonicalization cache in `path_guard.ex`, default `:beam` backend in `search.ex`, `output_mode: "digest"` and parallel `"batch"` in `shell.ex`).
  - `#155`: Added supervised `AB.Agent.MCPBridge` (with `fastsh_spec/1`) and `MCPList` / `MCPCall` tools in `apps/ab_agent`; added `{:ab_mcp, in_umbrella: true}` to `apps/ab_agent/mix.exs`.
- **Commit `3724154` (`perf(windows): ship persistent WinDaemon process host and parallel cold search`):**
  - Added persistent single-daemon Windows process host (`apps/ab_process/priv/win_daemon.ps1` + `apps/ab_process/lib/ab/process/win_daemon.ex`), supervised under `AB.Process.Supervisor` and wired into `AB.Process` and `AB.Process.Worker`. Uses `[IO.Pipes.AnonymousPipeClientStream]` and `type=16 (STDIN_CLOSED)` for broken-pipe detection, and string-based `@'...'@` worker scripts in `RunspacePool` to avoid DLR scope corruption.
  - Combined positive `.gitignore` rules into one compiled PCRE2 regex (`Gitignore.merge/2`) and parallelized `AB.Tools.Native.Search` directory walks across BEAM dirty-IO schedulers up to depth 5, pruning heavy vendor/env directories (`.git`, `.venv`, `node_modules`, `_build`, `deps`, `__pycache__`, `target`) before `lstat`.
- **Verification and tests (all pure Erlang/Elixir, `mix ab.audit_native` clean):**
  - `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix ab.audit_native`: passed.
  - `mix test apps/ab_workspace/test`: 29 passed in **44.4 s** (down from 225 s Windows baseline; faster than 56 s Linux baseline).
  - `mix test apps/ab_process/test/runner_test.exs`: 18 passed in 35.9 s; `windows_helper_checks.ps1`: passed.
  - `mix test apps/ab_agent/test`: 57 passed in 20.1 s.
  - `mix test apps/ab_tools/test`: 98/98 unit tests passed in 28.3 s (1 pre-existing unrelated `HashlineTest` StreamData flake generating `"\n"`).
- **Benchmarks (Windows, head-to-head vs real `fastsh v1.4.2`, N=25 p50):**
  - Cold 200-file search on `markitdown`: **3,500 ms -> 26.21 ms** (133x faster); cold grep: **600 ms -> 35.02 ms**; `WinDaemon` `git --version`: **698 ms -> 56.83 ms** (matching bare `Port.open` at 58.57 ms).
  - `agent_builder` vs `fastsh v1.4.2` (8/8 wins): ReadFile 1.74 vs 24.99 ms (14.3x), Grep 16.49 vs 94.93 ms (5.8x), Files 4.10 vs 49.56 ms (12.1x), Outline 0.61 vs 15.67 ms (25.5x), Diff 1.02 vs 16.69 ms (16.3x), Shell builtin 0.41 vs 15.67 ms (38.2x), `git --version` PwshSession 100.76 ms / WinDaemon 117.66 ms vs fastsh 143.26 ms.
- **Live OpenRouter end-to-end test (`mix ab.experiment`, `deepseek/deepseek-v4.1-flash-1017`, `$0.0404` total):**
  - Ran 3 heavy `microsoft/markitdown` issues (`3000`, `2817`, `2569`) in `tmp/e2e_heavy_3/` (gitignored): 0 `:tool_outcome_unknown` errors across 111 tool calls; issue `2569` resolved (`completed`, `check=true`, 0 errors); `3000.jsonl` `bash` latency dropped from 1,700-2,760 ms to 29 ms min / 208 ms p50; `2817` produced a passing diff before hitting the 300 s wall after a 140.8 s full `pytest` run.
- **Cross-OS impact:** All `#154` pure-BEAM fast-path improvements (parallel search, PCRE2 `.gitignore`, ETS file/path caches, `digest`/`outline`/`diff`/`batch`) and `#155` `AB.Agent.MCPBridge` apply identically on Linux and macOS. `#150` and `#153` (`WinDaemon`, `PwshSession`, Job Objects) are Windows-specific, while `#70` remains open for any Unix persistent process-host follow-on.
- **Issues closed:** `#53`, `#150`, `#153`, `#154`, `#155`. Progress posted on `#80`.
- **Housekeeping note:** If `OPENROUTER_API_KEY` is still set in the Windows User environment from the live test, clear it with `[Environment]::SetEnvironmentVariable("OPENROUTER_API_KEY", $null, "User")`.

- **Milestone 3 (Rung 18, `apps/ab_team`, `#19`) and supporting M7 improvements (`#121`, `#122`, `#128`):**
  - Built headless `:gen_statem` team runtime (`AB.Team.Run`) covering all 8 phases (`plan -> coordinate -> freeze -> acknowledge -> work -> verify -> review -> verdict`), disjoint write ownership (`AB.Team.Ownership`), acyclic task DAG scheduling (`AB.Team.DAG`), bounded objection loops (`AB.Team.Objection`), durable schema-versioned checkpointing (`AB.Team.Store`), typed verdicts feeding directly into `AB.Factory.Gate.evaluate/5` (`AB.Team.Verdict`), and `mix ab.team --help`.
  - Implemented `#121` (`AB.Agent.Subagent` read-only `:explore` and `:test_runner` subagents), `#122` (`AB.Provider.Usage.cache_hit_ratio/1` and `AB.Agent.PrefixCache`), `#128` (TDD/test-first worker briefs and self-teaching `--help` in `mix ab.team` and `mix ab.mcp.stdio`), `mix ab.mcp.stdio --repo` auto-exposing Explorer MCP tools, `AB.Web.Router` `put_root_layout` fix, and `AB.Desktop.Backend.Browser` Windows `Start-Process` fix.
  - Verified: `mix format --check-formatted`, `mix ab.audit_native`, `mix compile --warnings-as-errors`, and 148 tests across `ab_provider` (72), `ab_agent` (2 new), `ab_mcp` (8), `ab_factory` (49), `ab_web` (8), `ab_desktop` (4), `ab_team` (5).

### 2026-12-08 (Milestone 4 Native Code Explorer completed: Rungs 20, 21, 23, 24, 25, 26, 27 + MCP explorer tools)

- **Rung 20 (`apps/ab_index`):** Built parallel compiler-based Elixir (`Code.string_to_quoted/2`) and Erlang (`:epp` + `:erl_scan`/`:erl_parse`) code index, BEAM chunk introspection, BM25 full-text search, call and module dependency graphs with `:digraph_utils` SCC collapse, transitive impact analysis, incremental refresh (explicit changes and `git diff`), schema-versioned `AB.Data.BlobStore` persistence, supervised `AB.Index.Store`, and `AB.Index.BenchAdapter`. Passed `AB.Bench` with precision 1.0, recall 1.0, `incremental_matches_rebuild: true`, and 2,000-file scale target.
- **Rung 21 (`apps/ab_source`):** Built pure-Elixir lossless syntax lexers for Elixir, Erlang, EEx/HEEx, HTML, JSON, diff, SQL, C, JS, and plain-text fallback, folding ranges, snapshot/line tags compatible with `AB.Tools.Native.Lines`, XSS-safe HTML rendering, and `AB.Source.open_file/2`. Passed the 10,000-line Rung 19 file-open benchmark (under 250 ms) and StreamData lossless property tests.
- **Rung 25 (`apps/ab_summary`):** Built bottom-up dataflow summarizer over SCC waves (`AB.Summary.Dataflow`), OpenAI-compatible `/v1/embeddings` client and cosine similarity (`AB.Summary.Embeddings`), and BM25 vs embeddings MRR evaluator (`AB.Summary.Evaluator`).
- **Rung 26 (`apps/ab_lsp`):** Built supervised JSON-RPC stdio LSP client with streaming `Content-Length` framing (`AB.LSP.Framing`, `AB.LSP.Client`) and index bridge (`AB.LSP.IndexBridge`) tagging symbols and call-hierarchy edges with `{:lsp, server_name}` provenance and confidence.
- **Rungs 23 & 24 (`apps/ab_web`):** Built supervised multi-repo `AB.Web.Explorer.Workspace`, `ExplorerLive` (`/explorer`) with file tree, fuzzy finder, BM25 search with filters, highlighted source viewer with folding and outline, and components viewer (signature, docs, specs, callers/callees, behaviours, referencing tests, git history), plus `VisualizationsLive` (`/explorer/visualizations`) with all 7 deterministic SVG views via `AB.Graph.Runner`, `PanZoom` JS hook, SVG export, and WAI-ARIA accessibility checks.
- **Explorer MCP integration (`AB.Index.MCP` + `ab_mcp`):** Exposed `explorer_search`, `explorer_component`, `explorer_callees`, `explorer_callers`, `explorer_impact`, and `explorer_files` over `AB.MCP.Server.Handler`.
- **Rung 27 (`apps/ab_desktop`):** Built supervised `:wx` + `:wxWebView` native desktop window isolated from `AB.Web` (W1 crash isolation), with cross-OS system browser fallback (`AB.Desktop.Backend.Browser`).
- **Agentic Engineering Patterns audit (`docs/research/agentic-engineering-patterns-audit.md`):** Audited all 16 chapters of Simon Willison's guide against `agent_builder` and filed GitHub issues `#121` to `#128` across Milestones 4, 5, and 7.
- **Completed remaining Milestone 4 issues (`#42`, `#126`, `#127`):**
  - `#42` (`apps/ab_bench`): Retained exhausted adapter handles for retry before workspace removal, guarded retained workspace deletion against active handles/live workers on the same lease, deduplicated `Watcher.lease_waiters` by caller PID, and added startup-sweep non-deletion regression test.
  - `#126` (`apps/ab_index`, `apps/ab_mcp`): Added supervised `AB.Index.Hoard` for searchable working-example repositories and exposed `explorer_examples` via `AB.Index.MCP`.
  - `#127` (`apps/ab_web`): Added `AB.Web.Explorer.Walkthrough` linear walkthrough generator (mechanically sliced via `AB.Source`) and interactive step-through call trace + Markdown export in `AB.Web.ExplorerLive`.
  - Full M4 verification passed: `mix format --check-formatted`, `mix ab.audit_native`, `mix compile --warnings-as-errors`, and 430 tests across all 9 M4 apps (`ab_graph` 298, `ab_bench` 91, `ab_index` 9, `ab_lsp` 3, `ab_source` 6, `ab_summary` 3, `ab_mcp` 8, `ab_web` 8, `ab_desktop` 4).
- **Merged PR #129 (`88ca58f`) and closed Milestone 4 on GitHub (`13/13` issues closed).**
- **Live manual testing & UI quality feedback:**
  - Verified live indexing of `agent_builder` (534 files, 5,821 components, 13,254 call edges in ~7.6s) and live `curl` 200 OK across all routes and static assets.
  - Caught two real bugs during live testing: missing `plug(:put_root_layout, html: {AB.Web.Layouts, :root})` in `AB.Web.Router` (fixed in local working tree) and Windows `rundll32`/`cmd` stripping `&next=/explorer` on `/_auth` browser launch.
  - Owner reviewed the live `/explorer` UI and rejected its bare-bones visual quality. Filed `#130` (`Revamp Code Explorer and Visualizations UI to production IDE-grade quality`) with mandatory real-browser screenshot verification in light and dark themes.

### 2026-12-05 (Modal B200 + Instabox Terminal-Bench 2.0 3-way evaluation: Inkling-2-Mini fixed and completed; cleanly paused)

- **Diagnosed and fixed `thinkingmachines/Inkling-2-Mini` Modal serving errors:**
  - Confirmed initial v1 error (`ValueError: Inkling2 KV cache dtype must be one of ('auto', 'bfloat16')` from `--kv-cache-dtype fp8`) and v2 CLI-stop `KeyboardInterrupt`.
  - After removing `--kv-cache-dtype fp8`, Modal H100 (`sm_90`) passed model load (`21.69 GiB`) but failed during `profile_run` with `RuntimeError: launch, /workspace/csrc/inkling2/conv_mix.cu:978, no kernel image is available for execution on the device` because `vllm/vllm-openai:inkling-2-mini` omits Hopper (`sm_90`) cubins.
  - Switched to Modal `B200` (`inkling-2-mini-b200`, reusing the cached image and `inkling2-mini-hf-cache` weights). Loaded in 22.1s (`21.68 GiB` VRAM, `133.02 GiB` KV cache, FlashAttention 4) and passed `/v1/models`, reasoning, and `bash` tool-calling verification cleanly.
- **Completed 3-way Terminal-Bench 2.0 (`terminal-bench-sample@2.0`, 10 tasks / 30 trials) on `thinkingmachines/Inkling-2-Mini`:**
  - Executed all 30 trials sequentially on `box-c40b62` (78.1 min wall time; 0 vLLM server errors; ~0.6-1.0s/turn; 88.7% prefix cache hit rate; DSpark mean acceptance length 4.3-4.9 tokens; disk steady at 61% / 5.9 GiB free).
  - **Results** (saved in `docs/benchmarks/tb20_inkling2_mini_report.md` and `docs/benchmarks/tb20_inkling2_mini_results.jsonl`):
    - `ab_agent --mode native` (`#114`): **5/10 (50.0%)**, 0 crashes, mean 24.2 turns, 489.9k tokens, 111.3s.
    - `ab_agent --mode freehand` (`#114`): **4/10 (40.0%)**, 0 crashes, mean 24.3 turns, 624.9k tokens, 106.4s.
    - `microsoft/FreeHand` (0.1.1): **4/10 (40.0%)**, 3 container crashes (`polyglot-c-py`, `regex-log`, `sqlite-with-gcov`) + 1 `AgentTimeoutError` (`qemu-startup`, 900.2s), mean 44.1 turns / 867.0k tokens / 244.1s (non-crash).
  - **Harness follow-ups confirmed:** `:incomplete_turn` immediate aborts (4/20 `ab_agent` trials), `:provider_unavailable` mid-run halts (3/10 `:native` trials), and `:model_outcome_unknown` on turn 1 (`qemu-alpine-ssh` `:freehand`).
- **Clean shutdown & cost:**
  - Stopped `inkling-2-mini-h100` (~7.7 min, ~$0.50) and `inkling-2-mini-b200` (92.8 min, ~$9.67); verified 0 active Modal apps (~$10.17 combined, covered by remaining Starter credits).
  - Paused `box-c40b62` cleanly.

### 2026-12-04 (Modal H100 + Instabox Terminal-Bench 2.0 3-way evaluation: Spark-X2.6-4B done, Inkling-2-Mini staged; cleanly paused)

- **Completed 3-way Terminal-Bench 2.0 (`terminal-bench-sample@2.0`, 10 tasks / 30 trials) on `XHToken/Spark-X2.6-4B`:**
  - Hosted `XHToken/Spark-X2.6-4B` on Modal (`SGLang nightly-dev-cu13-20260827-20621aa1`, `--tool-call-parser spark25 --reasoning-parser qwen3 --context-length 131072`). Initial `L4` test measured only **26.6 decode tok/s** (too slow for high-effort reasoning turns); upgraded to **Modal H100** (**210.7 decode tok/s**, ~8x faster).
  - Executed all 30 trials on Instabox `box-c40b62` (0 Freestyle credits used; Docker pruned after every task; disk held steady at 61% / 5.9 GiB free) using `ab_agent_release_114.tar.gz` (`/data/home/ab/ab_agent_rel_114/ab_agent/bin/ab_agent`) and `/data/home/ab/ab_agent_modal_harbor.py`.
  - **Results** (saved in `docs/benchmarks/tb20_spark_x26_4b_report.md` and `docs/benchmarks/tb20_spark_x26_4b_results.jsonl`):
    - `ab_agent --mode freehand`: **5/10 (50.0%)**, 0 crashes, mean 26.0 turns, 602.1k tokens, 199.3s.
    - `microsoft/FreeHand` (0.1.1): **3/10 (30.0%)**, 3 container startup crashes (`polyglot-c-py`, `regex-log`, `sqlite-with-gcov`) + 3 `AgentTimeoutError`s, mean 38.9 turns / 682.5k tokens / 431.6s (non-crash).
    - `ab_agent --mode native` (`#114`): **2/10 (20.0%)**, 0 crashes, mean 39.6 turns, 1,045.7k tokens, 180.7s (4/10 hit 60-turn cap; 1/10 failed turn 1 on `:incomplete_turn`).
  - **Harness gaps identified for follow-up:** (1) `:native` turn-compression gap on small/shell-heavy tasks (`#114`), (2) immediate abort on `:incomplete_turn` (`regex-log` turn 1) instead of bounded retry/nudge, (3) `:model_outcome_unknown` halt on long reasoning streams (`build-cython-ext` halted at turn 20 with 7/11 tests passing), (4) `:tool_outcome_unknown` halt on `:freehand` `bash` timeouts (`chess-best-move` turn 55).
- **Staged `thinkingmachines/Inkling-2-Mini` on Modal H100 (ready for next session):**
  - Model: 26.4B total / ~3.4B-5.4B active looped MoE in NVFP4/MXFP8 (~20 GB checkpoint) with built-in DSpark speculator.
  - Official image `vllm/vllm-openai:inkling-2-mini` is already built and cached on Modal (with `add_python="3.12"` so Modal binds cleanly).
  - **Root cause of initial startup error fixed:** `--kv-cache-dtype fp8` failed with `ValueError: Inkling2 KV cache dtype must be one of ('auto', 'bfloat16')`. Removed `--kv-cache-dtype fp8` from the Modal script (`C:\Users\Azeez\.gemini\antigravity-cli\brain\c3ff84a1-d917-4982-a72d-bfe233843264\scratch\modal_inkling2_h100.py`).
  - Modal volumes created: `inkling2-mini-hf-cache`, `inkling2-mini-vllm-cache`.
  - Instabox runner script already pushed and executable at `box-c40b62:/data/home/ab/run_tb20_inkling2.sh`.
  - **To resume in next session:**
    1. Deploy Modal H100: `$env:MODAL_IMAGE_BUILDER_VERSION='2025.06'; uvx modal deploy <path-to-modal_inkling2_h100.py>` (or copy the script into `docs/benchmarks/` or scratch; image is already cached).
    2. Warm up `https://syedazeez337--inkling-2-mini-h100-serve.us-east.modal.run/v1/models` and verify tool calling + tok/s.
    3. `instabox resume box-c40b62` and run `instabox exec --background box-c40b62 -- 'MODAL_BASE="https://syedazeez337--inkling-2-mini-h100-serve.us-east.modal.run" /data/home/ab/run_tb20_inkling2.sh'`.
- **Clean shutdown & credits:**
  - All Modal apps (`spark-x26-4b-l4`, `spark-x26-4b-h100`, `inkling-2-mini-h100`) are **stopped** (0 active containers).
  - Modal Starter credits remaining for December 2026: **`$16.06`** of `$30.00` (`-$13.94` applied, `$0.00` billed).
  - All Instabox boxes (`box-c40b62`, `box-aef8ab`, `unearth-trial`, `fresh-1026`) are **suspended** (`box-c40b62` preserved with Docker pruned).

### 2026-12-02 (evening: Milestone 1 CLOSED 20/20; PR #101, #102, #103 Lean 4/Lynx, and #111 P0/P1 hardening merged; Milestone 8 created)

- **PR #101 (`703f60e`, merged, closing `#92` to `#100`):** Wired `AB.Tools.Native.*` (`read_file`, `search`, `edit_file`, `create_file`, `shell`) into `AB.Agent.Engine` with untrusted/redacted tool errors; raised real-repo budgets and accepted `:max_tokens` compaction summaries; added OpenRouter target/gateway/secret scrubbing and trailing empty-delta SSE usage handling; added bounded single-gateway HTTP 429 retry; added `AB.Harness.Plugins.OpenCode`; added single-file `search`; made `turn_timeout_ms` configurable (180s) and `chunk_timeout_ms` default 45s; added `:system_prompt` and CLI budget flags. Claude Round 2 `Ready to merge`, 3-OS CI green (`46858987560`).
- **Milestone 1 CLOSED (`20/20` issues closed, `0` open):** Closed `#8` (`Rung 7: Model provider`) with Numes (`numes_live_test.exs --only live`, 1.1s) and OpenRouter (`deepseek/deepseek-v4.1-flash-1017`, solving `agentplay` Issue #76 with `1715 passed, 3 skipped`) live smoke verification evidence; closed GitHub Milestone 1.
- **PR #102 (`317ead3`, merged):** Zero-breakage deduplication without touching any M2 to M6 modules: added shared `AB.Platform.Retry.windows_fs/2`, `AB.Platform.Path.case_key/2`, `AB.Platform.start_registry/2`, `AB.Platform.provider_secret_env_vars/0`, and `forge_secret_env_vars/0`; switched non-`mix` native checks in `AB.Factory.Exec.check/2` to direct `cwd:` execution (keeping Windows `.cmd`/`.bat` shims on `priv/check.exs` and `:enoent` mapped to `{:command_exit, 127}`); removed dead `AB.Agent.Tools.Read`. Claude Round 2 `Ready to merge`, 3-OS CI green (`46874514776`).
- **PR #103 (`1b9b842`, merged):** Adopted Lynx (`{:lynx, "~> 0.2", only: :lean}`, pure Elixir, passes `mix ab.audit_native`) with isolated `:lean` Mix env (`lean-toolchain` `v4.36.0`, `config/lean.exs`, `mix test.lean`), 5 kernel-checked Lean 4 theorems for `AB.Factory.Gate` (`apps/ab_factory/laws/gate_laws_test.exs`), pure-BEAM `Parser.oid?/1`, `Receipt.validate/2`, and `Gate.evaluate/5`, and dedicated `lean-verify (ubuntu-latest)` CI job (2m25s). Installed `elan` + Lean `v4.36.0` inside `abtest` on `box-c40b62`. Claude Round 2 `Ready to merge`, all 4 CI jobs green (`46900992107`).
- **Milestone 8 created (`Formal verification (Lean 4 / Lynx)`):** Filed 7 scoped issues (`#104` to `#110`) covering `Gate`, `Policy`, `Path`, `Journal`, `Engine`, BEAM mailbox cleanliness, and `SSE.Parser`, and wrote `docs/guide/lean-verification.md`.
- **PR #111 (`a8988cb`, merged):** Fixed P0/P1 security and reliability bugs from the raw-code audit: hardened `Search` (`core.fsmonitor=false`, `core.hooksPath`, `protocol.file.allow=never`, `GIT_CONFIG_GLOBAL/SYSTEM`, `env_mode: :clean`, UNC rejection on `gitdir:` and `commondir`), hardened `Workspace.Git` (`env_mode: :clean` with `SSL_CERT_FILE`/`SSL_CERT_DIR` and ssh `SSH_AUTH_SOCK`), hardened `PathGuard` (rejecting Windows UNC, `\\?\UNC\`, `\??\UNC\`, `//?/UNC/`, and `GLOBALROOT` symlink targets), re-verified canonical path inside `EditFile` `PathLock`, buffered 4 KiB redaction margin before UTF-8 truncation in `Shell`, propagated `open_timeout` in `AB.Provider.HTTP`, aligned `Workflow.@agent_wait` (930s) and `Issue.@deadline` (2,400s), and ordered `.lake` cache after `mix ab.audit_native` in `lean-verify`. Claude Round 2 `Ready to merge`, all 4 CI jobs green (`46924653958`).
- **Clean pause:** `main` at `a8988cb`; all session worktrees and branches deleted; zero background tasks running; `box-c40b62` idle and preserved. Local uncommitted docs on `main`: `docs/status/runlog.md` and `docs/guide/lean-verification.md`.

### 2026-12-02 (afternoon: real-repo trial on Entelligence-AI/agentplay #76, OpenRouter + OpenCode setup; paused cleanly)

- **Environment on `box-c40b62`:**
  - Cloned `https://github.com/Entelligence-AI/agentplay` (`2f34d9b`) to `/data/home/ab/agentplay` on branch `fix/issue-76` (clean working tree) and pushed `agent_builder` `main` (`a794b71`) to `/data/home/ab/main`.
  - Installed `python3` + `python3-pytest` and `opencode 1.19.5` (`/usr/local/bin/opencode`) inside `abtest`, and installed `/usr/local/share/ca-certificates/instabox-proxy.crt` in `abtest`'s CA trust store so `ab_httpc` TLS verification works with Instabox's transparent Secrets proxy.
  - Selected and pushed `NUMES_API_KEY` (`api.numes.ai`) and `OPENROUTER_API_KEY` (`openrouter.ai`) on `box-c40b62`.
  - Verified `mix test apps/ab_provider/test/numes_live_test.exs --only live` passed in 1.1s inside `abtest`.
- **Real-world gaps found in `ab_agent` and `ab_provider` during live trials (patched on `box-c40b62:/data/home/ab/main`, backed up in `.worktrees/_logs/agentplay-wip/`):**
  1. `AB.Agent.Engine` on `main` still used the legacy 1,500-byte stub tools (`AB.Agent.Tools.{Read, Write, List}`) instead of `AB.Tools.Native.modules()`, and `tool_text/1` only handled raw binaries instead of map results/errors. Patched on the box to use `AB.Tools.Native.modules()` with `[:read, :write, :shell]` effects and full live JSON output formatting.
  2. `AB.Agent.Options` defaulted `context_tokens` to `16_000` (triggering early compaction on real Python files) and `apply_summary/3` rejected `:max_tokens` summaries; raised to `64_000` and accepted `:max_tokens` text summaries.
  3. `numes.ai` free tier (`deepseek/deepseek-v4.1-flash:free`) ran 11 live turns cleanly (`read_file`, `search`, `shell`) on `agentplay` Issue #76, then hit 10 RPM HTTP 429 and mid-stream drop on turn 11 (`:ambiguous` operator hold, no files modified). Added `:not_processed` HTTP 429 backoff retry in `AB.Agent.Gateway`.
  4. Added OpenRouter support (`AB.Provider.OpenAICompatible.openrouter_target/1`, `OPENROUTER_API_KEY`/`OPENROUTER_MODEL` in `AB.Agent.Options`) and fixed `AB.Provider.OpenAICompatible.dispatch/3` to accept OpenRouter's trailing empty-delta `"choices"` chunk carrying `"usage"` in `{:await_done, stop}`. Live `AB.Provider.Failover.turn` against `deepseek/deepseek-v4.1-flash-1017` passed (`content: ["BLUE"]`, `cost: 1.32e-5`).
  5. Drafted `AB.Harness.Plugins.OpenCode` (`opencode run --format json --dir ... --auto`), verified `opencode run --format json -m opencode/big-pickle` inside `abtest`; needs atom/string plugin ID lookup fixed in `AB.Harness` (`{:error, :unknown_plugin}` when called with `:opencode`).
- **Real-project trial (`Entelligence-AI/agentplay` Issue #76) SUCCEEDED on `box-c40b62`:**
  - `mix ab.agent run` (OpenRouter `deepseek/deepseek-v4.1-flash-1017`, job `ea314462`) autonomously edited `python/src/agentplay/builder.py` (+119/-23 lines across 5 `edit_file` calls) before hitting the 48-turn cap (just before adding the tests).
  - Verified all 3 Issue #76 repro cases pass:
    - Long `Write` (>2,000 chars): `files=['out.txt']`, `targets=[{'file': 0, 'touch': 'edit', 'op': 'create'}]`
    - Two-file Codex `apply_patch`: `files=['a.py', 'b.py']`, `targets=[{'file': 0, 'touch': 'edit', 'op': 'modify'}, {'file': 1, 'touch': 'edit', 'op': 'create'}]`
    - Long Codex `apply_patch` (>2,000 chars): `files=['big.py']`, `targets=[{'file': 0, 'touch': 'edit', 'op': 'modify'}]`
  - Full `agentplay` `pytest` suite passes: **1,715 passed, 3 skipped in 22.50s**.
  - Filed 9 GitHub issues tracking every real-world gap discovered during the trial: `#92`, `#93`, `#94`, `#95`, `#96`, `#97`, `#98`, `#99`, `#100`.
- **Clean pause:** verified no running `beam` or `opencode` processes in `abtest`, no background tasks locally, and all box-only patches saved in `.worktrees/_logs/agentplay-wip/`.

### 2026-12-02 (Milestone 1 completion: PR #88 and PR #91 merged; #66, #50, #56 closed)

- **PR #88 (`feat/process-cwd-env`) merged (`d751a5a`):** reran failed macOS CI (`22m40s` green, joining green Linux `11m32s` and Windows `30m22s`), squash-merged to `main`, pulled `main`, and removed `.worktrees/process-cwd-env`.
- **Moved `#53` (Windows launch cost, ADR 0003, `perf`)** from Milestone 1 to Milestone 7 (`Hardening, speed and simplification`) to match the runlog.
- **PR #91 (`feat/m1-shell-66`) built, cross-family reviewed, and merged (`a794b71`; closes `#66`, `#50`, `#56`):**
  - Implemented `AB.Tools.Native.Shell` (`apps/ab_tools/lib/ab/tools/native/shell.ex`) with direct argv execution (no shell wrapper), symlink-verified `cwd`, `env_mode: :clean`, pre-launch credential rejection across `command`/`args`/`stdin`/`env`, bounded output with secret redaction and UTF-8 sanitization, confirmed exit status (or `{:error, {:unknown_effect, reason}}` on interruption/hard output limit), and 8 tests including a 5.5s silent-child test and interruption sentinel test.
  - Wired `cwd: brief.worktree` in `AB.Harness.External` and enabled live launches for `ClaudeCode` and `Agy` plugins.
  - Fixed `#50` in `ab_process`: added `:atomics` shard tracking + end-of-shard plan skip in `AB.Process.Guardian` so an oversized shard never starves later shards, and moved `Task.Supervisor.start_child/2` out of `AB.Process.Admissions` `handle_call` into `AB.Process.AdmissionLaunchers` so a stalled `AB.Process.Tasks` never delays existing starter deadlines.
  - Fixed `#56` deterministically by waiting for `AB.Process.Children`, `Admissions`, and `Guardian` to drain after abrupt 32-worker kills in `fault_test.exs`.
  - Cross-family review with Claude (`claude.exe -p --permission-mode plan`): Round 1 caught `:receive_timeout` vs `:timeout` polling in `shell.ex`, `bytes_read`/`bytes_returned` distinction, and mismatched `transport.ex` timeout vs `worker.ex`; all fixed in `06bd8fb`, and Round 2 returned `Verdict: Ready to merge` (0 blockers).
  - 3-OS CI passed (`ubuntu-latest` `10m56s`, `macos-latest` `16m17s`, `windows-latest` `40m35s`). Squash-merged to `main`, cleaned up branch and worktree.
- **Remaining in Milestone 1:** only `#8` (`Rung 7: Model provider`, owner live API smoke test recording from local SecretStore).

### 2026-11-30 (Milestone 1 merges: Rung 13, Rung 8 impl, #82; PR #88 in CI)

- **Root workspace synced to `main`:** switched from already-merged `refactor/audit-overhaul` to `main` while preserving `docs/status/runlog.md`.
- **Rung 13 (`apps/ab_factory`, #14) merged (PR #81, `2d37f6b`):** diagnosed the macOS failure in run `46261868752` as a single transient `ab_httpc` timeout flake (`ab_factory` passed 49/49 on all three OSes). Reran macOS (`23m9s` green), then squash-merged PR #81.
- **Rung 8 native tools (`apps/ab_tools`, #9) merged (PR #89, `5ccd1eb`):** ran Claude confirming review (`.worktrees/_logs/08-tools-impl-review-claude-r3.md`), which caught 1 remaining blocker (#13: `git grep` redaction used a whole-file substring check that could leak a PEM key line if identical text appeared outside the key block). Fixed `redact_git_matches/3` in `search.ex` to compare each match against its exact line index in raw vs redacted file lines, added the duplicate-line PEM regression test, and fixed `SearchTest` env poisoning order (`git config` before `System.put_env`). Linux verification passed 65/65, Claude confirmed `Verdict: Ready to merge` (`08-tools-impl-review-claude-r4.md`), and 3-OS CI passed (`ubuntu-latest` 12m4s, `macos-latest` 25m42s, `windows-latest` 40m5s). Squash-merged to `main`.
- **Factory cleanup follow-up (#82) and README Timeline merged (PR #90, `129d9e4`):** added `AB.Workspace.worktree_path/2`, updated `AB.Factory.Workflow.cleanup_verification/3` to handle `{:error, :worktree_head_changed}` via `git checkout --force --detach <head>`, `reset --hard`, `clean -ffdx`, and `Workspace.remove/2`, added an integration test with a committing check command, and updated `README.md` Timeline statuses. Passed Linux checks, Claude review (`fix-82-review-claude.md`, `Ready to merge`), and 3-OS CI (`ubuntu-latest` 7m36s, `macos-latest` 24m26s, `windows-latest` 38m58s). Squash-merged to `main`.
- **Process cwd/env (#66, PR #88, `feat/process-cwd-env`):** fixed both round-2 blockers (`:file.read_file_info(path, [:raw])` bypassing `file_server_2` in `admissions.ex`; bounded hold script, timed stdout reads, and stdin-close teardown in `unix_helper_checks.sh`). Passed Linux `ab_process` (106/106) and Claude review (`process-cwd-env-review-claude-r3.md`, `Ready to merge`). First CI run passed macOS (23m53s) and Linux (12m7s) but timed out on Windows in `windows_helper_checks.ps1` (`worker_cwd_env` nested `powershell.exe` exceeded 15s wait); bumped read wait to 35s and test timeout to 90s (`f272e9b`). Second run passed Windows (30m22s) and Linux (11m32s); macOS passed `ab_process` 106/106 but hit pre-existing flakes in `AB.HTTPC.ChaosTest` and `AB.Bench.WorkerTest`, and the next macOS rerun (`142022226189`) was cancelled after 15m with `steps: []` (GitHub macOS arm64 runner capacity). Left PR #88 open to respect the 3-OS green merge gate; next session can run `gh run rerun 46455623767 --failed` and squash-merge PR #88 once green.
- **Cleanup:** removed merged worktrees and local branches (`11-harness`, `13-factory`, `08-tools-impl`, `fix-factory-head-changed`, `refactor/audit-overhaul`).

### 2026-11-29 (late evening: Rung 11 merged, Milestone 7 audit overhaul merged)

- **Milestone 7 (`Hardening, speed and simplification`) created and organized:** assigned #68 to #80, created #83 (explicit state machines), #84 (simplification), and #85 (invariants and property tests). Assigned orphan issues #82 to Milestone 1 and #42 to Milestone 4, labeled #53 with `perf`, and updated `README.md`.
- **Audit overhaul merged (PR #87, `refactor/audit-overhaul` -> `main`):**
  - Fixed 11 invariant counterexamples across `ab_policy`, `ab_data`, `ab_httpc`, `ab_tools`, and `ab_agent`.
  - Added 6 StreamData property test suites (`ab_policy`, `ab_httpc`, `ab_tools`, `ab_journal`, `ab_provider`, `ab_workspace`).
  - Shipped performance wins: `AB.Agent.Engine.register_tools/0` ETS fast path (#68), `approx_json_bytes/1`, `AB.Tools.Redact` bound-before-redact and combined regex, `AB.Bench.Workspace` concurrent scratch writes, `AB.HTTPC.SSE.Parser` `:binary.match/3` + iodata (#79), and `AB.Graph` force/SVG/geometry optimizations (#78).
  - Converted implicit state machines to explicit ones (#83): `AB.Agent.Server` (`:gen_statem`), `AB.Journal.Disk.Writer` (`:gen_statem`), `AB.Data.Schema.Isolator`, `AB.Forge.Writer`, `AB.HTTPC.SSE.Parser`, `AB.Provider.Turn`, `AB.Forge.Pagination`, and `AB.Workspace.Git.Parser`.
  - Shipped Tier 1 deduplication (#84): moved 372 LOC of test helpers out of `apps/ab_tools/lib/ab/tools/testing/` to `apps/ab_tools/test/support/`, consolidated `AB.Observe.Telemetry` helpers, unified `cancel_timer_field/2` in `ab_httpc`, removed duplicate `check_max_get_bytes/2` in `ab_data`, and extracted shared validators in `AB.Graph.Layout`.
  - Cross-family review by Claude (`.worktrees/_logs/audit-overhaul-review-claude.md`): 0 blockers (`Ready to merge`), 5 non-blocking Should-fixes tracked for follow-up. 3-OS CI passed (`ubuntu-latest` 4m46s, `macos-latest` 7m21s, `windows-latest` 10m33s). Squash-merged to `main`.
- **Rung 11 (`apps/ab_harness`, #12) built and merged (PR #86, `rung/11-harness` -> `main`, closes #12):**
  - Implemented `AB.Harness` behaviour, registry, supervisor, runner (`:gen_statem`), `Native` adapter (`ab_agent`), and `External` adapters (`ClaudeCode`, `Agy`) with 18 passing tests/properties on both Windows and Linux (`box-c40b62`).
  - Cross-family review by Claude (`.worktrees/_logs/11-harness-review-claude.md`, `11-harness-review-claude-r2.md`) caught 3 blockers, all fixed: `:receive_timeout` chunk loop for briefs over 60s, refusing live `ClaudeCode`/`Agy` launches with `:cwd_not_supported` until `AB.Process` supports `:cwd` (#66), and `AB.Agent.cancel/1` propagation on harness cancel or deadline (including late cancel registration).
  - 3-OS CI passed (`ubuntu-latest` 3m20s, `macos-latest` 6m51s, `windows-latest` 9m10s). Squash-merged to `main`.
- **Tooling note:** `codex` in PowerShell had no binary source and hung when piped; `C:\Users\Azeez\.local\bin\claude.exe -p --permission-mode plan` was used for cross-family reviews per the runlog fallback rule. Note also that the root workspace is still checked out on `refactor/audit-overhaul` (already squash-merged) with local `docs/status/runlog.md` edits and untracked `docs/architecture/`; switch to `main` and pull at the start of the next session while preserving `docs/status/runlog.md`.

### 2026-11-29 (evening: rung 13 PR, CI fixes; stopped by the owner)

- **Owner rule:** the owner's Windows PC is low on memory. Claude Code repeatedly killed local background commands. The owner said to do the work on Linux (box-c40b62) and leave Windows-native runs until memory is available. GitHub CI still covers Windows and macOS.
- **Rung 13 (factory, #14):** committed on `rung/13-factory`, merged main, opened **PR #81**. Follow-up issue **#82** covers Neon's nit: `cleanup_verification/3` does not handle `{:error, :worktree_head_changed}`.
  - CI run 1 failed on macOS (33 of 48) and Windows. Cause, found by Codex: git records worktrees under the physical path, while the factory compared the aliased spelling (`/var` vs `/private/var` on macOS, 8.3 names like `RUNNER~1` on Windows). The backlink check failed before the `after_external` checkpoint. Fixed in `1572c65`, which resolves the workspace root through `git rev-parse --show-toplevel` and adds a symlinked-root test (skipped on Windows).
  - CI run 2: Linux and macOS passed. Windows was cancelled at the 30-minute job limit while ab_factory ran (the suite takes about 27 minutes on Windows). Commit `f1c29d7` raises `timeout-minutes` to 60 in `.github/workflows/ci.yml`; the real speed-up is #69 and #71.
  - CI run 3 (run 46261868752, on `f1c29d7`): Linux passed. **macOS failed and has not been diagnosed yet** (the failed-log extract came back empty; look at the full log). Windows was pending when the work stopped. Next: diagnose macOS, and do not merge #81 until all three are green.
- **Box finding:** `abtest`'s PID 1 is `sleep infinity`, which never reaps orphans. Zombies pile up (about 2,300 per ab_factory run) until fork fails at pids.max 9551. One box run of the fix failed 19 of 48 tests for this reason alone. **Run `docker restart abtest` before every box run.** From Git Bash, `instabox exec` mangles `/data/...` paths; use PowerShell. A rerun (job bfa2f36b) was stopped on the owner's request, and the container was restarted.
- **Process cwd/env (#66, `.worktrees/process-cwd-env`):** Codex round 2 review (`_logs/process-cwd-env-review-codex-20261129-175229.md`) has 2 blockers left: (1) the cwd `File.stat` goes through OTP's shared file server, so a stalled mount can block file I/O across the BEAM; use a raw metadata read in the bounded starter; (2) the Unix live-cwd test can orphan its target when the `lsof` probe fails. The 2-round cap is reached, so this needs an owner decision (third round, or merge plus follow-ups).
- **Rung 8 implementation (#9, `.worktrees/08-tools-impl`):** round 2 had 8 blockers. Neon fixed them (`_logs/08-tools-impl-neon-20261129-134739.report.md`), but those fixes are unreviewed. The cap is reached, so this also needs an owner decision.
- **Warm launcher (#53, `.worktrees/warm-helper`):** uncommitted and unverified natively. Deferred until the PC has memory (Windows-only work).

### 2026-11-29 (later: speed analysis and performance stories)

- The owner asked for the whole application to be 100x faster, then asked that Neon analyse it independently, with no input from Claude. Neon (`gemini-4-neon-xhigh`, plan mode) reported: 100x is impossible on one issue's end-to-end time; 3 to 10x is realistic; 50 to 1,000x is possible on local overhead; 4 to 20x is possible on throughput. The report is in `.worktrees/_logs/speed-analysis-neon-20261129-142814.md`.
- The owner asked for literature research and stories filed as issues. Filed #68 to #79 (label `perf`), each with a story, the current behaviour, acceptance criteria and sources (papers, OTP docs, Raymond Chen, Brendan Gregg, Marc Brooker, Fred Hebert, LLMCompiler, SWE-agent, Agentless, Anthropic docs). #80 tracks them in a recommended order. Every story requires a measured baseline before it merges.
- The rung 13 native run passed 3 times out of 3 on Linux, but failed 6 of 46 tests on Windows, all on the verify path of `test/integration_test.exs`. I am rerunning that file alone on Windows with its full log in `.worktrees/_logs/r13-win-integration-*.log`.

### 2026-11-29 (Claude orchestrating; Neon and Codex both build and review each other)

- Merged rung 2 (#40), rung 4 durable journal (#51), rung 9 workspace (#54), rung 6 HTTP client (#55), rung 7 provider with numes.ai, crowllm and failover (#59), rung 8 interface (#61), rung 10 agent engine (#62), rung 12 forge adapter (#64), the ab_bench flake fix (#58) and ADR 0003 (#60).
- GitHub Actions stopped for a billing limit on the private repository; the owner made the repository public after a full-history secret scan found only fake test fixtures.
- Owner set up provider keys in a local PowerShell SecretStore. Live: numes.ai `deepseek/deepseek-v4.1-flash:free` answers plain and tool turns; crowllm `deepseek-v4-flash-0731:free` is a valid id but was rate-limited and slow; crowllm answers 503 for an unknown model id.
- Lessons: rungs 8 and 12 kept generating credential findings until the trust model was written down (the BEAM node is one trust domain; untrusted code runs only as OS processes without credentials) and the privileged-credential path was removed from tool dispatch; `instabox push` does not delete files removed locally, so stale files must be removed on the box.

### 2026-11-28 (Claude, review only; development still paused)

- Status review for the owner. No code, worktree or agent changes.
- Found that post-merge CI on `main` (`b1b3cd5`) is red: `ab_bench` W8 admission tests in `worker_test.exs` failed on Windows (2) and Linux (1), though PR #43's own CI was green. Probably timing-sensitive; not yet filed as an issue. The run for #41 on `main` was also red.
- The Neon quota on the second account should have reset at about 17:35 today.
- Updated Codex CLI 0.171.0 to 0.172.0 (`codex update`); agy 1.5.19 was already the latest (`agy update`).
- Ran two independent whole-project direction reviews from one shared prompt (`.worktrees/_logs/direction-review-prompt.md`): `direction-review-codex-20261128.md` (gpt-6.2-sol, high) and `direction-review-neon-20261128.md` (gemini-4-neon-xhigh, plan mode). Both: red `main` first, rung 2 exit-86 is `remove_lease` rmdir before the reap lock is released, park rung 14, focus on M1, change the review loop. They disagree on rung 6 (Neon: simplify and merge first; Codex: restart the transport around a narrower contract).
- Lesson: PowerShell rejects `< $null`. Pipe the prompt to `codex exec ... -` instead.

### 2026-11-24 (Claude orchestrating; Neon builds on a new agy account, Codex reviews; paused by owner at 08:12)

- Rung 19 merged (#43, `b1b3cd5`) after 7 Codex rounds and two CI-only test fixes (a monitor set up after the worker could already be dead; an `ab_data` flake). The owner chose to merge with the last compound-failure findings in #42. Filed #44 (`ab_data` flake) and #45 (`ab_graph` `bounded_float/4` crash) from CI.
- A startup sweep added to rung 19 in round 6 could delete another VM's live workspace. It was removed instead of patched. Lesson: each fix round can add new attack surface; prefer subtractive fixes.
- Rung 2: four more Codex rounds (3, 4, 6 blockers). Real fixes include macOS Bash 3.2 PID lookup, worker liveness from guardian monitors instead of Registry presence, failed identity lookups treated as unknown, bounded sharded recovery scans, admission with a handshake and deadline, and Unix group-leader loss. Test-harness bugs found and fixed: a UTF-8 BOM in the Windows fixture's stdin, exit-vs-return in `unix_helper_checks.sh`, test-owned ports killing the test with `:epipe`. The owner approved one final round; its follow-up fix was cancelled by the pause. See "Current state".
- Tooling: the Monitor tool needs bash (missing here). Sonnet 5.5 in headless agy is unusable as a builder (it probes with `run_command`). Both scripts now take `-AgyModel`.

### 2026-11-23 (evening, Claude orchestrating; Neon builds, Codex reviews; paused by owner)

- Took backup refs of all four uncommitted worktrees before delegating.
- Rung 6: found the handoff's 78/78 was flaky. Codex confirming review found 10 blockers and 7 should-fix. Neon's fix round first failed to compile, then compiled with 2 failing and 1 flaky test.
- Rung 19: Neon fixed all 10 review items, the Linux handle leak, a flaky W8 test (two real retry bugs) and a kill-classification regression. Green on Windows and Linux.
- Rung 2: Neon fixed all 8 review items and the Linux boot-sweep time. Integrator found `exec ... 2>/dev/null` silencing all stderr in `process.sh` and an untested no-flock path; Neon fixed both plus a `$$` lock collision. Green on Windows and Linux.
- Rung 14: green on both OSes after Neon's round; Codex confirming review found 4 new blockers and 6 should-fix; Neon's next round was cut off by quota.
- Paused at the owner's request. See the PAUSED section at the top.

### 2026-11-23 (afternoon, Antigravity + Codex `gpt-6.2-sol` review rounds)

Resumed work on all 4 in-flight rungs (`02-process`, `19-bench`, `06-httpc`, `14-http`) with cross-family Codex `gpt-6.2-sol` reviews via `scripts/review-rung.ps1 -Engine codex`.

- **Rung 6 (`06-httpc`):** Fixed all test server `:badarg`/TLS issues and compiler warnings, ran Codex review (`06-httpc-review-codex-20261123-121454.md`, 10 blockers and 10 should-fix), implemented all 10 blockers and 9 should-fix items (including synchronous `Finch.stream_while/5`, manual redirects in `redirect.ex`, streaming `:zlib.safeInflate/2` in `compression.ex`, RFC 9110 header checks, `stream_outcomes` ETS table, idle evictions, and `Mint.HTTPError` redaction), and added regression tests. Windows passed **78/78** (`format`, `compile --warnings-as-errors`, `ab.audit_native`, `test`). Linux verification was interrupted for handoff and is the immediate next step before confirming Codex review.
- **Rung 19 (`19-bench`):** Rebased and fixed all 5 blockers and 4 should-fix items from `19-bench-review-codex-20261123-140638.md` (dedicated `AB.Bench.HandleCleanups` pool, metadata-only ETS scans in `watcher.ex`, `close_failed` ordering, post-restart release cleanup, bounded admission mailbox, 12 multi-group scale probes, `!important` SVG checks). Windows passed **61/61**; Linux passed **60/61** (`worker_test.exs:673` `handle_count() == 0` failed). Confirming Codex review (`19-bench-review-codex-20261123-142341.md`) identified 6 narrower blockers and 4 should-fix items.
- **Rung 2 (`02-process`):** Fixed SIGPIPE, `KeyError :stdin`, Linux orphan leaks (down to 0 live non-zombie processes), and all 6 blockers and 3 should-fix items from `02-process-review-codex-20261123-134912.md` (including `.Handle` pinning, `.child` sidecar tracking and cleanup in `transport.ex`, `start_time` verification before PGID/PPID and after `SIGSTOP`, `REAP <id>` guardian commands, and round-robin sweep cursors). Windows passed **70/70**; Linux passed **73/74** with 0 live non-zombie orphans (`fault_test.exs:462` boot sweep took 6750ms vs 5000ms). Confirming Codex review (`02-process-review-codex-20261123-142323.md`) identified 5 blockers and 3 should-fix items.
- **Rung 14 (`14-http`):** Rebased on `main`, fixed prior review blockers and passed **84/84** on both Windows and Linux. Confirming Codex review (`14-http-review-codex-20261123-135904.md`) identified 6 blockers (ThousandIsland `:recv`/`:send` telemetry leaks, `MatchError.term` in exception telemetry, `id: :_`/nil ETS wildcard safety, `start_ref`-scoped cancel, async `ServerManager` startup, and WebSocket `:delegate` state wrapping) and 8 should-fix items.
- Operational notes learned: pass `--timeout 180` (whole seconds) to `instabox exec`; always invoke `review-rung.ps1 -Engine codex` with `< NUL` so Codex does not hang waiting on stdin; use `:gen_server.check_response/3` for `reqids` and `:zlib.safeInflate/2` on OTP 29.
- No commits were made yet because no rung has reached a 0-blocker "Ready to merge" Codex review yet.

### 2026-11-23 (earlier)

Resumed from a stall: four rungs (2, 3, 5 and 22) were implemented, but none had been committed, finally reviewed or PR'd. The previous session had ended after the builders' last fix rounds on 2026-11-22.

- Verified all four natively, then ran cross-family reviews. Each found 5 to 7 blockers. Ran fix rounds and confirming reviews. Merged rungs 5 (#36), 22 (#37) and 3 (#38).
- Found that headless Neon ends its turn on any denied shell command or out-of-worktree read. Adapted the scripts (#39) and added `scripts/review-rung.ps1` (#35).
- Recorded that rungs 3 and 5 need rung 1, and recomputed the waves (#35).
- The owner moved Neon to a second account. Roles changed: Neon builds, Codex reviews.
- Started rungs 19 (Codex, before the role change), 14 and 6 (Neon). Fetched and audited Bandit, Plug, Req, Finch and Mint. Merged the telemetry `override: true` fix (#41).
- Pushed rung 2 as draft PR #40 to get macOS and Linux CI. Both failed the process-tree tests.
- Set up the instabox Linux testbed. Proved the `setsid` root cause there and briefed Neon. Neon's tree-walk fix made those tests pass, but leaks and SIGPIPE remain.
- Integrator reviews caught an unbounded supervisor call in rung 3's isolator and approved a private-message dependency in rung 22 (documented in PR #37).
- Stopped a stale agy process from 09:24 that had hung on the merged rung 3 and locked its leftover folder.
- The second Neon account hit its quota at about 11:30. The owner paused development; the last four sessions finished and nothing new was started. Wrote the checklist and this runlog.
