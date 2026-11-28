# Status checklist, 2026-11-23 (updated 14:48)

Development resumed on the 4 in-flight rungs with Codex `gpt-6.2-sol` cross-family reviews. Full detail, review file paths, and exact next steps are in `docs/status/runlog.md`.

## Merged rungs

- [x] Rung 0: skeleton, three-OS CI and native-code audit (#30)
- [x] Rung 1: platform layer (#32)
- [x] Rung 3: data and contracts (#38, closes #4). Built by Neon, reviewed by Codex and Neon, final isolator review by Claude. 131 tests.
- [x] Rung 5: observability and test harness (#36, closes #6). Built by Claude, reviewed twice by Neon, fixes by Codex. 112 tests.
- [x] Rung 22: graph layout engine (#37, closes #23). Built by Neon, reviewed three times by Codex, final fixes by Codex, reviewed by Claude. 291 tests.

Every merged rung passed CI on Windows, macOS and Linux and the native-code audit.

## Merged process and plan changes

- [x] BEAM-native, all-weather design is binding (#31)
- [x] Shared dependency specs are identical in every app; reuse merged rungs (#33)
- [x] Rung 1 is recorded as a need of rungs 3 and 5, and the waves are recomputed. Adds `scripts/review-rung.ps1` (#35).
- [x] Roles: Neon builds, Codex reviews. Adds `-Task` to `scripts/build-rung.ps1` (#39).
- [x] Shared telemetry spec gains `override: true`, which Bandit needs (#41)

## Rungs in progress (uncommitted or draft)

| Rung | Worktree | State | Next step |
| --- | --- | --- | --- |
| 6 HTTP client (#7) | `.worktrees/06-httpc` | All 10 blockers and 9 of 10 should-fix items from `06-httpc-review-codex-20261123-121454.md` implemented with regression tests (synchronous `Finch.stream_while/5`, manual redirects, `:zlib.safeInflate/2`, strict RFC 9110 headers, `stream_outcomes` ETS, idle eviction, `Mint.HTTPError` redaction). Windows: **78/78 pass**, 0 warnings, audit green. | Run Linux verification on `box-c40b62` (`--timeout 180`), run confirming Codex review, commit on `rung/06-httpc`. |
| 19 Explorer benchmark (#20) | `.worktrees/19-bench` | Fixed prior 5 blockers and 4 should-fix items (dedicated `HandleCleanups` pool, metadata-only ETS scans, `close_failed` ordering, 12 scale probes, `!important` SVG check). Windows: **61/61 pass**. Linux: **60/61** (`worker_test.exs:673` `handle_count() == 0`). Latest Codex review (`19-bench-review-codex-20261123-142341.md`): **6 blockers, 4 should-fix**. | Fix 6 blockers, 4 should-fix items, and Linux test failure; re-verify Win+Linux, re-run Codex review, commit. |
| 2 Process runner (#3) | `.worktrees/02-process`, draft PR #40 | Fixed SIGPIPE, `KeyError :stdin`, Linux orphan leaks (**0 live non-zombie procs**), and prior 6 blockers and 3 should-fix items (`.Handle` pinning, `.child` sidecar and `transport.ex` cleanup, `start_time` checks, `REAP <id>`). Windows: **70/70 pass**. Linux: **73/74** (`fault_test.exs:462` took 6750ms vs 5000ms). Latest Codex review (`02-process-review-codex-20261123-142323.md`): **5 blockers, 3 should-fix**. | Fix 5 blockers, 3 should-fix items, and Linux boot-sweep timing; re-verify Win+Linux, re-run Codex review, commit. |
| 14 HTTP server (#15) | `.worktrees/14-http` | Rebased on `main`. Prior fix round passed **84/84** on both Windows and Linux. Latest Codex review (`14-http-review-codex-20261123-135904.md`): **6 blockers, 8 should-fix** (ThousandIsland `:recv`/`:send` telemetry leaks, `MatchError.term` leak, `id: :_`/nil wildcard guard, `start_ref` cancel, async `ServerManager` startup, WebSocket `:delegate` wrapper). | Implement 6 blockers and 7 code should-fix items + tests; verify Win+Linux, run confirming Codex review, commit. |

## Not started

Rungs 4, 7 to 13, 15 to 18, 20, 21 and 23 to 28. By the recomputed waves:
- Wave 3 can start now: rung 4 (needs 1 and 3) and rungs 20 and 21 (need 3).
- Rung 15 (UI shell) waits for rung 14.
- Rung 7 (model provider) waits for rung 6.

## Known issues and follow-ups

- [ ] Rung 22's 2,000-node ceiling is still the provisional 10 s constant. Rung 19 sets the target at 5 s per layout. Update it after rung 19 merges; `ab_graph` cannot depend on `ab_bench`.
- [ ] The `ab_data` test "enforces the deadline in validate_isolated/3 and kills the worker" failed once under heavy parallel load. It passed 6 of 6 times on its own. Watch for flakiness.
- [ ] `docs/architecture/` (overview PNG and SVG) is untracked. Decide whether to commit it.
- [ ] `docs/plan/ladder.md` omits rung 5 (`ab_observe`) from rung 14's Needs list (noted in rung 14 review).
- [ ] `ab_data` JSV/Jason interaction noted in rung 6 review (`06-httpc-review-codex-20261123-121454.md` should-fix #10).
- [ ] Neon's second account reached its individual quota at about 11:30 on 2026-11-23. It resets in about 126 hours, around 2026-11-28 17:35.

## Environment notes

- Linux testbed: instabox box `box-c40b62`, kept as the permanent testbed. Tests run in an Ubuntu 24.04 container (`abtest`) with OTP 29.1.2 and Elixir 1.20.5, using `LANG=C.UTF-8`. Pass `--timeout 180` (whole seconds) to `instabox exec`, and never run two test runs concurrently against `abtest`. macOS is only available through GitHub Actions.
- Codex reviews: always invoke `scripts/review-rung.ps1 -Engine codex` with `< NUL` so Codex does not hang waiting on stdin. Codex's sandbox cannot open native ports (`Port.open` returns `:einval`), so native tests must run on the host, on the testbed or in CI.
- Headless agy ends its turn when a shell command is denied, and it cannot read outside its worktree. Neon writes code without running it, and the integrator runs `mix check` and sends the output back.
- Pushing uses a token header in environment variables; plain `git push` has no credential helper on this machine.
