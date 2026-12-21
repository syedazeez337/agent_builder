# Release Acceptance Record (Gates G1–G5)

Date: 2026-12-21  
Branch: `feat/v10-lean-agent-g1`  
Toolchain: Erlang/OTP 29.1.2, Elixir 1.20.5 (pure Erlang/Elixir, zero native NIFs)

## Consolidated Umbrella Architecture (#169)

The umbrella has been trimmed from 26 apps down to **13 core production apps** plus **6 optional standalone apps**:

- **11 Headless Agent Core Apps (`ab_agent` release):**
  `ab_platform`, `ab_process`, `ab_data`, `ab_journal`, `ab_observe`, `ab_httpc`, `ab_provider`, `ab_tools`, `ab_workspace`, `ab_index`, `ab_agent`
- **+ 2 Autonomous Factory Core Apps (`ab_factory` release = 13 apps):**
  `ab_forge`, `ab_factory`
- **6 Optional Standalone Products (`ab_console` / dev-eval):**
  `ab_http`, `ab_graph`, `ab_mcp`, `ab_web`, `ab_bench`, `ab_harness`
- **Archived / Merged (7 removed):**
  `ab_team`, `ab_summary`, `ab_desktop` archived; `ab_policy` merged into root `rel/native_audit.ex`; `ab_release` merged into `ab_observe`; `ab_source` and `ab_lsp` merged into `ab_index`.

## Gate Status Summary

| Gate | Requirement | Local Verification Evidence | Status |
| --- | --- | --- | --- |
| **G1** | Lean BEAM Agent v10 + 4-Way Bakeoff | v10-A/B/C/D (`#172`–`#175`), `#161`, `#164`, `#165`, Harbor adapter & 4-way statistical scorer (`#166`) implemented and unit/property tested. Live 4-way Harbor cloud/Instabox benchmark run pending external API execution. | Code & Scorer Verified / Live Cloud Run Pending |
| **G2** | Safe Factory (`#167`) | Canonical `AB.Factory.Config` <-> `AB.Agent.Options` contract (no mock bypass), unified candidate-bound `AB.Workspace.Receipt` with non-empty `AB.Factory.Proof` enforcement in `AB.Factory.Gate` and `AB.Forge` PR bodies, and `AB.Workspace.Git` worktree routing verified in `apps/ab_factory/test/phase5a_p0_test.exs`. | Verified |
| **G3** | Recoverable Factory (`#167`) | Persistent supervised `AB.Factory.Dispatcher` under `AB.Factory.Dispatchers` with journal-backed crash recovery, bounded concurrency, and operator pause/resume/cancel verified in `ab_factory` tests. | Verified |
| **G4** | Operable Factory (`#168`) | Authoritative `AB.Web.Console.Hub` / `ConsoleLive` controls wired to `AB.Factory.Dispatcher` and `AB.Agent`, strict fault isolation (Hub crash chaos test), and exactly-once telemetry deduplication (`AB.Observe.Telemetry.execute_once/4` + `AB.Observe.Recorder`) verified in `apps/ab_web/test/ab/web/console_authoritative_test.exs`. | Verified |
| **G5** | Shippable Product (`#170`) | Three OTP release profiles (`ab_agent` 11 apps, `ab_factory` 13 apps, `ab_console`), `AB.Release.Smoke.verify/1`, updated `scripts/release-smoke.ps1`, W1–W11 all-weather matrix + sustained chaos test (`apps/ab_observe/test/ab/all_weather_matrix_test.exs`), and `mix ab.audit_native`. | Verified (Windows local; macOS/Linux via CI) |
