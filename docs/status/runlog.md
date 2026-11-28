# Run log

The working log for agent_builder. Read this first in every new session, then `docs/status/2026-11-23-checklist.md` for the short status. Add a dated entry at the top of "Sessions" at the end of every session. Keep the "Current state" and "How to resume" sections true; replace them rather than append.

## Current state (PAUSED by the owner, 2026-11-24 08:12)

Nothing is running. No agy or Codex sessions of ours are active (the owner's own interactive `agy` may be open; leave it alone).

### Merged on `main` (head `b1b3cd5`): 6 of 29 rungs

| Rung | Issue | PR | App | Tests |
| --- | --- | --- | --- | --- |
| 0 Skeleton, CI, native audit | #1 | #30 | `ab_policy` | 25 |
| 1 Platform layer | #2 | #32 | `ab_platform` | 63 |
| 3 Data and contracts | #4 | #38 | `ab_data` | 131 |
| 5 Observability and test harness | #6 | #36 | `ab_observe` | 112 |
| 19 Explorer benchmark | #20 | #43 | `ab_bench` | 87 |
| 22 Graph layout engine | #23 | #37 | `ab_graph` | 291 |

Process PRs merged: #31, #33, #34, #35, #39, #41.

Open follow-up issues: #42 (rung 19 compound cleanup failures, deferred by the owner), #44 (flaky `ab_data` `validate_isolated/3` deadline test, rung 3), #45 (`ab_graph` `Budget.bounded_float/4` raises on bignum plus subnormal input, rung 22). #44 and #45 can fail CI on unrelated PRs; rerun the failed job.

### Rungs in flight (worktrees under `.worktrees/`, uncommitted work)

Backup refs exist in each worktree: `refs/backup/<slug>-20261123-2156`, `-20261123-2257`, `-20261124-0812` (pause). Restore with `git checkout <ref> -- .` inside the worktree.

**Rung 2, process runner** (`.worktrees/02-process`, branch `rung/02-process`, issue #3, draft PR #40, WIP commit `dd50d84` on old `main` `b9e3f99`)
- Was being finished when the owner paused. Eight Codex review rounds this session; blockers went 6, 3, 4, 6. The owner allowed "one more round, then stop"; that round was cancelled mid-way by the pause.
- Last verified state (before the cancelled follow-up): Windows 89/89 x3, no leftover helpers; Linux 91/92 x3, 0 orphans. The one Linux failure: `unix_helper_checks.sh` blocker-6 check exits 86 at line 1009. The leader-loss reap works (child, grandchild killed, bystander spared), but the lease, `.child` sidecar or shard dir `aa/` is left behind; probably the reap lock file in the same shard dir blocks the rmdir.
- The cancelled Neon follow-up may have partly edited `process.sh` or `unix_helper_checks.sh`. Its state is in `refs/backup/02-process-20261124-0812`, so re-run the checks before trusting the worktree.
- Latest review: `.worktrees/_logs/02-process-review-codex-20261124-072446.md` (6 blockers), with fixes applied by Neon's final round. A confirming review of that round has not been run.
- Next: (1) run Windows x3 and Linux x3 with orphan checks; (2) if the exit-86 check still fails, send it to Neon (`-Continue`, conversation saved); (3) Codex confirming review; (4) merge only at 0 blockers. If blockers keep appearing in code added the round before, ask the owner (as for rung 19).

**Rung 14, HTTP server** (`.worktrees/14-http`, branch `rung/14-http`, issue #15, not pushed, based on `b9e3f99`)
- Windows 98/99 after an interrupted round. Latest review `14-http-review-codex-20261123-224154.md` (4 blockers, 6 should-fix) is at `apps/ab_http/tmp/review2.md`. Its last complete round was 99/99 on Windows and Linux.

**Rung 6, HTTP client** (`.worktrees/06-httpc`, branch `rung/06-httpc`, issue #7, not pushed, based on `b9e3f99`)
- Compiles; format fails at `stream.ex:918`; Windows 92/94 (`host_limits_test.exs:365` and `:202` pass a function to `AB.Observe.Fault.inject/3`; `client_test.exs:1010` W7 test flaky). Latest review `06-httpc-review-codex-20261123-215605.md` (10 blockers, 7 should-fix). Log: `.worktrees/_logs/06-httpc-integrator-windows-20261123.log`.

### Not started

Rungs 4, 7 to 13, 15 to 18, 20, 21 and 23 to 28. Can start now: 4 (needs 1, 3), 21 (needs 3); 20 needs 2. Critical path: 0, 1, 3, 6, 7, 10, 11, 13, 16, 28.

### Known issues

- `docs/architecture/` (overview PNG and SVG) is untracked and of unknown origin. Ask the owner before committing it.
- `docs/status/` (this runlog and the checklist) is not committed yet.
- `docs/plan/ladder.md` omits rung 5 (`ab_observe`) from rung 14's Needs list.

## Roles and rules (owner decisions)

- **Claude** (Claude Code) is the orchestrator and integrator, and the only one who pushes and merges. Since 2026-11-23 evening (owner): Claude edits no product code at all, not even format fixes. It runs every native check and Linux run, routes exact failures to Neon, sends reviews to Codex, takes backup refs and keeps this runlog.
- **Neon** (agy, `gemini-4-neon-xhigh`) builds. Since 2026-11-23 it builds all new rungs.
- **Codex** (`gpt-6.2-sol`) reviews only. It builds nothing new.
- Every change gets a review from a different model family than its author. While Neon is unavailable, Claude reviews Codex's work.
- At most three rungs in flight. One worktree and branch per rung (`rung/NN-name`). One PR per rung, linked to its issue (issue number = rung + 1).
- Merge gate: CI green on Windows, macOS and Linux; native-code audit green; cross-family review addressed; integrator review passed.
- Pure Erlang/Elixir. No NIFs, no Rust, no WSL or Docker for the product. `docs/principles/beam-robustness.md` is binding.
- No `Co-Authored-By` trailers. No em dashes or emojis in prose.
- Never push, merge, rebase shared branches, or change git config without owner/integrator action. Commit each rung cleanly on its own branch using `git commit -F <temp_file>` (delete temp file afterward).

## How to resume

1. Read this file. Order agreed with the owner: one rung at a time, finished to merge. Rung 2 first, then 14, then 6. At most three rungs in flight; do not start new rungs until those land.
2. Per rung: Neon fix (`build-rung.ps1 -Engine neon`, `-Continue` when the conversation is on the current account, else `-Task`), then integrator checks (Windows `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix ab.audit_native`, app tests x3, and Linux x3 on `box-c40b62` with orphan checks), then Codex confirming review (`review-rung.ps1 -Engine codex`, invoked through `cmd /c "... < NUL"`). Repeat until 0 blockers.
3. Merge: commit on the rung branch with `git commit -F <file>` (no `Co-Authored-By`), push with the token header, open or update the PR (`Closes #<rung+1>`), wait for CI with a background `gh run watch <id> --interval 30 --exit-status`, then `gh pr merge N --squash --match-head-commit <sha>`. Pull `main`, delete the remote and local branch, remove the worktree.
4. Update this runlog at the end of every session. Never run two `instabox` test runs at once. Never delete `box-c40b62`.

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
