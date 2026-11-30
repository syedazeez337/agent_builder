# Component ladder (v3)

Plan of record, 2026-11-22. v2 took in the Codex and agy reviews (`docs/reviews/`). v3 adds the native code explorer as its own track and gives every rung an explicit **Needs** list, which `docs/plan/parallel.md` turns into parallel waves. Feature IDs (`AN-`, `RA-`, `CK-`) point to `docs/features/tracker.md`; that tracker is a catalog, not a scope.

## Decisions

| # | Decision | Source |
| --- | --- | --- |
| D1 | Cross-platform: Windows, macOS, Linux. Native on Windows; never WSL or Docker | Owner |
| D2 | Built from the ground up in Erlang/Elixir. No Rust | Owner |
| D3 | Allowed: the official OTP distribution (including `crypto` and `wx`) and any pure Erlang/Elixir Hex package | Owner |
| D4 | Not allowed: dependencies that ship C/Rust NIFs or Go/Rust binaries (exqlite, tree-sitter bindings, sqlite_vec, rustler, esbuild, Tailwind v4, file_system, makeup_syntect). Rung 0 enforces this | Plan |
| D5 | Any agent harness (Claude Code, Codex, agy, ...) is a plugin. The core works with none installed | Owner |
| D6 | Small OS scripts (PowerShell, `sh`) and small hand-written browser JavaScript hooks are documented exceptions | Review |
| D7 | Build a thin path end to end first: one issue to one merged PR, on all three OSes | Reviews |
| D8 | A native, top-notch code explorer with a components viewer and built-in visualizations is a first-class product, built on the same stack | Owner |

## Rules for every rung

- A rung starts only when every rung in its **Needs** list is merged. Nothing in milestone 1 depends on the console, MCP, teams or the explorer.
- A rung is done only when its checks pass in CI on `windows-latest`, `macos-latest` and `ubuntu-latest`.
- Every external effect (process spawn, file publish, model call, PR, merge) is written as an intent before it happens and as an outcome after. After a crash, an intent without an outcome is reconciled or held for the operator; it is never blindly repeated.
- Failure tests are part of done: kill points, malformed input, and OS-specific edge cases.
- A rung's public interface (behaviours, typespecs, schemas) is merged first as a small PR, so dependent rungs can build against it with mocks before the implementation lands.
- **BEAM-native and all-weather** (`docs/principles/beam-robustness.md`, binding): every rung uses supervision, crash isolation, state machines, registries, explicit timeouts, back-pressure, bounded process memory and telemetry where they apply, and its done criteria include tests for the weather conditions (W1 to W11) it is exposed to.

## Facts this plan relies on

| Fact | Status |
| --- | --- |
| A child started through a Port is orphaned with its grandchildren when `erl.exe` is hard-killed | Measured on Windows |
| A PowerShell guardian that kills tracked trees on stdin EOF cleaned them up in about 0.4 s | Measured on Windows, happy path only |
| `File.rename/2` over an existing file is not atomic on Windows | Codex, from OTP 29.1.2 source |
| The BEAM cannot create symlinks with Developer Mode alone | Codex, from OTP 29.1.2 source |
| Elixir 1.20's `JSON` decodes `null` to `nil`; OTP `:json` gives `:null` | Measured, Codex |
| `disk_log` is durable only after `sync/1`; Mnesia `disc_copies` keeps whole tables in RAM | Reviews, OTP docs |
| Anthropic has no embeddings API | Reviews |
| `claude -p` stream-json output needs `--verbose`; `codex exec -` reads the prompt from stdin and is one-shot; `codex app-server` is multi-turn | Reviews |
| Pure-Elixir Makeup lexers exist for Elixir, Erlang, EEx/HEEx, HTML, JSON, diff, SQL, C, JS | Hex, 2026-11-22 |
| OTP's `wx` on Windows ships `WebView2Loader.dll`, so a native window hosting the local UI needs nothing outside OTP | Checked on this machine |

## BEAM features and weather per rung

Principle and weather IDs refer to `docs/principles/beam-robustness.md`. This table is the minimum; reviewers reject a rung that misses its row.

| Rung | BEAM features it must use | Weather it must survive (tested) |
| --- | --- | --- |
| 1 Platform | Pure functions; injectable OS adapter for tests | W6 file locks and AV retries, W9 odd paths, W11 OS differences |
| 2 Process runner | One supervised process per child, port monitoring, guardian, `max_heap_size` on output buffers, labels | W1, W2 orphan reaping, W8 many children, W9 output floods, W11 |
| 3 Data and contracts | Streaming hashing and blob writes, binaries by reference, property tests | W5 disk full, W6, W9 malformed JSON and huge payloads |
| 4 Journal | One writer process per log, `sync/1` at effect boundaries, projections in ETS, repair on boot | W1, W2 power loss, W5, W10 schema versions |
| 5 Observability | `:telemetry`, process labels, injectable clock, fault-injection and chaos helpers | Provides the tools to test W1 to W11 everywhere |
| 6 HTTP client | Supervised connection pools, circuit breaker process, per-chunk timeouts, token buckets in ETS/atomics | W3, W4, W7 resume after sleep, W8 |
| 7 Model provider | One supervised process per stream, back-pressure to the agent, usage counters | W3, W4, W9 malformed streams |
| 8 Tools and security | One task per tool call under a `Task.Supervisor`, `max_heap_size`, timeouts per tool | W1 mid-tool crash, W8, W9 hostile output |
| 9 Workspace | Serialized git operations per repository through one process, bounded retries | W2 interrupted git, W6 Windows locks, W11 |
| 10 Agent engine | `GenServer` per agent under `DynamicSupervisor` and `Registry`, rebuild from journal, `handle_continue` | W1, W2, W3 provider loss mid-turn, W7 |
| 11 Harness plugins | One supervised process per external harness, port monitoring, version checks | W1 harness crash, W3, W9 protocol drift |
| 12 Forge adapter | Rate-limit aware process, retry with `Retry-After` | W3, W4 |
| 13 Minimal factory | `:gen_statem` per issue, event-driven dispatcher, `rest_for_one` where order matters | W1, W2 at every effect boundary, W10 |
| 14 to 16 Web | Supervised endpoint, LiveView processes per session, PubSub with bounded fan-out | W1 a crashed view never affects runs, W8 many viewers |
| 17 MCP | One process per connection and per session, timeouts per request | W3, W9 hostile servers and clients |
| 18 Team runtime | `:gen_statem` per run, task DAG with supervised workers | W1, W2 mid-plan, objection loops bounded |
| 19 to 26 Explorer | Indexing as supervised, partitioned work with bounded concurrency; ETS read models; incremental refresh | W1 mid-index, W8 huge repos, W9 binary and minified files, W11 |
| 27 Desktop shell | `wx` process supervised separately from the server | W1 window crash leaves the server running |
| 28 Releases | Ordered shutdown, graceful drain, per-user service restart policy | W2, W7, W10 |

---

## Milestone 1: one issue, end to end

Goal: an issue in the ledger becomes a merged PR. One worker in a private worktree, verification bound to the candidate, a durable report, a gate bound to the reviewed head, merge only by the dispatcher, controlled from the command line.

### Rung 0. Skeleton, CI and policy
- **Needs:** none.
- Mix umbrella; `scripts/setup-beam.ps1` plus `setup-beam.sh` for macOS and Linux with the same pins (OTP 29.1.2, Elixir 1.20.5); CI matrix on the three OSes (compile with warnings as errors, format check, tests).
- Release smoke test: build and boot a minimal `mix release` on each OS.
- Native-code audit: a Mix task that fails if any resolved dependency has `c_src/`, a `Makefile` build step, `elixir_make`, `rustler`, or a native binary in `priv/`.
- Repository conventions: app layout, naming, PR template, commit style.
- **Done when:** the empty app, its release and the audit pass on all three runners.

### Rung 1. Platform layer
- **Needs:** 0.
- OS detection; path normalization; case-insensitive comparison on Windows and default macOS; path containment.
- Executable resolution with `PATHEXT`; prefer a real `.exe`; `.bat` and `.cmd` only through tested adapters; large or untrusted text through stdin.
- File writes: temp file, flush, rename; readers tolerate the non-atomic Windows replace; anything that must be atomic is a new immutable file or a git ref.
- No dependence on creating symlinks.
- **Done when:** a property suite of path, executable and file operations passes identically on the three OSes, including spaces, Unicode and shell metacharacters.

### Rung 2. Process runner
- **Needs:** 1.
- Ports with argument lists; streamed lines or JSON lines; exit status; timeouts; stdin; bounded output.
- Tree kill: `taskkill /T /F` on Windows; a process group per child on Unix.
- Guardian per node (PowerShell or `sh`) that kills registered trees on stdin EOF. Boot reaper kills a recorded PID only after confirming start time and command line.
- **Done when:** tests on all three OSes cover a hard BEAM kill with child and grandchild, the guardian dying first, a crash between spawn and registration, an early parent exit, and a detached grandchild; supported cases are documented.

### Rung 3. Data and contracts
- **Needs:** 0, 1.
- Elixir `JSON` at all boundaries; missing versus null handled explicitly; sortable IDs; SHA-256 hashes.
- JSON Schema validation (evaluate `jsv` first) for tool arguments, reports and plugin results.
- Content-addressed blob store on disk for large payloads.
- **Done when:** schema cases for the chosen dialect pass, and blobs round-trip and deduplicate.

### Rung 4. Journal and state
- **Needs:** 1, 3.
- One authoritative append-only log per run (`disk_log`, checksummed records, `sync/1` at every effect boundary); projections rebuilt into ETS on boot; durable indexes in CubDB updated with their last-applied sequence.
- Effect intents and outcomes; reconciliation on boot; retention and pruning.
- **Done when:** fault injection before dispatch, after external success, and before sync always recovers to a correct or operator-held state.

### Rung 5. Observability and test harness
- **Needs:** 0, 1.
- `:telemetry` across the stack; structured logs with rotation and metadata; process-label conventions; a diagnostics command framework.
- **All-weather test kit** for every other rung: fault-injection hooks at named points; a chaos helper that kills random children of a supervision tree under load and asserts the tree converges with no lost or duplicated effects; an injectable clock (no real sleeps in tests); simulated disk-full, file-lock and network-loss adapters; StreamData (pure Elixir, test-only) for property tests.
- **Done when:** the kit is exercised by its own tests on all three OSes, a chaos run against a sample tree converges, and a diagnostics command reports environment facts on each OS.

### Rung 6. HTTP client
- **Needs:** 3, 5.
- `Req` (Finch, Mint) with TLS peer and hostname verification against the OS store; SSE parser; per-host limits; circuit breaker; no blind retry of an interrupted billable POST.
- **Done when:** tests pass for a wrong-host certificate, non-200 responses, SSE split across chunks, partial tool arguments, and an error event after HTTP 200.

### Rung 7. Model provider
- **Needs:** 6.
- Provider behaviour (messages, tools, streaming, reasoning effort, usage); **scripted mock provider** replaying recorded conversations; Anthropic Messages adapter, then OpenAI-compatible; token and cost accounting.
- **Done when:** a tool round-trip passes against the mock in CI and against the live API in a local smoke test.

### Rung 8. Tools and security core
- **Needs:** 2, 3, 4.
- Tool registry with schemas; per-actor permissions; effect intents on every call; native tools (tagged read, search via `git ls-files`/`git grep` or our walker, tagged edit with snapshot checks, create, shell).
- Untrusted output delimited and labeled as data; secrets redacted everywhere; role-scoped credentials; workers never get merge or forge-write credentials.
- **Done when:** a stale edit is rejected, a forbidden tool refused, a secret never reaches the journal unredacted, and an interrupted tool is journaled as unknown.

### Rung 9. Workspace
- **Needs:** 2, 4.
- Git CLI wrapper; one worktree per issue pinned to a base commit; candidates are immutable commits; verification receipts bound to a commit hash; publishing by conditional ref update or lease-protected push; unrelated local edits preserved.
- **Done when:** verification binds to the candidate, publishing refuses a moved branch, and unrelated edits survive.

### Rung 10. Native agent engine
- **Needs:** 4, 7, 8.
- One `GenServer` per agent under a `DynamicSupervisor` and `Registry`; model and tool loop; context compaction; budgets; checkpoint per turn; restart from the journal; project instruction and skill loader; CLI operator controls.
- **Done when:** an agent finishes a small task in a worktree after being killed mid-run, using the mock provider in CI.

### Rung 12. Forge adapter
- **Needs:** 2, 3, 6.
- GitHub through `gh` or REST: PRs, checks, comments, merge with the expected head SHA, rate limits; forge-write credentials only with the dispatcher.
- **Done when:** a merge is refused when the head moved after review, against a test repository.

### Rung 13. Minimal factory
- **Needs:** 9, 10, 12.
- Native worker behind a worker-engine behaviour. Journaled issue ledger, `gen_statem` lifecycle, dispatcher and CLI control plane. Cross-family review and a pure gate bind approval, verification and policy version to the candidate SHA. Only the dispatcher merges. Tier C requires an owner decision.
- **Milestone 1 done when:** on all three OSes, an issue goes from ledger to merged PR with only the gate deciding, a tier C change stops for the owner, and kill tests at every effect boundary recover.

## Milestone 2: watch and connect

### Rung 11. Harness plugins
- **Needs:** 2, 3, 10.
- Worker-engine plugin behaviour: brief and worktree in; event stream and typed result (`completed`, `failed`, `blocked`, `cancelled`, `unknown`) plus report out. Discovery, capabilities, version checks, per-plugin config.
- Plugins: native engine (built in); Claude Code, Codex, agy (optional, external).
- **Done when:** one brief runs through the native engine and one external plugin with schema-valid results; CI uses recorded streams.

### Rung 14. HTTP server
- **Needs:** 0, 5.
- Bandit and Plug on loopback; Host-header check against DNS rebinding; per-session access token.
- **Done when:** a foreign Host header or a missing token is refused.

### Rung 15. UI shell and component kit
- **Needs:** 14.
- Phoenix LiveView with its prebuilt JavaScript and plain CSS; no esbuild, Tailwind or `file_system`.
- Shared by the factory console and the code explorer: layout, navigation, command palette, keyboard shortcuts, light and dark themes, accessible components (tables, trees, tabs, split panes, virtualized long lists, code view frame, toasts).
- **Done when:** a component gallery page renders every component, keyboard navigation works, and accessibility checks pass.

### Rung 16. Factory console
- **Needs:** 13, 15.
- Runs, transcripts, tool calls, gate decisions, owner questions, budgets, and the same controls as the CLI.
- **Done when:** a live run streams to the browser, can be paused, and an owner question can be answered from it.

### Rung 17. MCP
- **Needs:** 2, 3, 6, 14.
- Pinned revision (2026-07-28 now); client over stdio and Streamable HTTP; then stdio server; then HTTP server (loopback with token, or OAuth 2.1 if exposed). Evaluate `ex_mcp` first.
- **Done when:** our client uses a third-party server, and Claude Code and Codex call tools on our server.

## Milestone 3: teams

### Rung 18. Team runtime
- **Needs:** 13.
- Headless `gen_statem` per run (plan, coordinate, freeze, acknowledge, work, verify, review, verdict); verdict is gate evidence; write ownership; task DAG; objection handling. Panels, mid-run onboarding, shared memory and specialists deferred.
- **Done when:** two workers with disjoint ownership complete a frozen plan, and an objection is handled.

## Milestone 4: native code explorer

A local, keyboard-driven code explorer that reads repositories, understands their components, and draws them. It runs in the browser from our own server, and optionally in a native desktop window (rung 27). Agents use the same index through MCP. It does not depend on the factory.

### Rung 19. Explorer benchmark and fixtures
- **Needs:** 0, 1, 22.
- Fixture repositories (Elixir, Erlang, mixed, with recursion, macros, dynamic calls, renames); named queries with expected symbols; performance targets: index a 2,000-file repo, open a file, render a graph.
- **Done when:** the benchmark runs in CI and reports accuracy and timings.

### Rung 20. Code index
- **Needs:** 1, 2, 3.
- Repository ingestion with exclusions and `.gitignore`; Erlang and Elixir through the compiler (`Code.string_to_quoted/2`, `:epp`, `:erl_scan`, `xref` on compiled BEAM files); components: modules, functions, macros, structs, behaviours and callbacks, protocols, GenServers, supervisors, LiveViews, routes, schemas; specs and docs.
- BM25 full-text index; symbol index; call graph and module dependency graph with a confidence per edge and unresolved edges kept; recursive components collapsed with `digraph_utils`; references and definitions.
- Incremental refresh from `git diff`, checked against a full rebuild. Stored in CubDB plus the blob store.
- **Done when:** the rung 19 benchmark passes its accuracy targets for BEAM languages, and incremental equals full rebuild on every fixture.

### Rung 21. Syntax highlighting and source model
- **Needs:** 3.
- Server-side highlighting with pure-Elixir Makeup lexers (Elixir, Erlang, EEx/HEEx, HTML, JSON, diff, SQL, C, JS); plain-text fallback; new lexers written on Makeup and NimbleParsec when needed.
- Source model: lines, token spans, folding ranges, line tags shared with rung 8 tools.
- **Done when:** highlighting is snapshot-tested per language and a 10,000-line file renders within the rung 19 target.

### Rung 22. Graph layout engine
- **Needs:** 0.
- Pure Elixir layouts rendered to SVG: layered (Sugiyama) for call and dependency graphs, tidy tree for supervision and module trees, force-directed for general graphs, squarified treemap for size and churn; edge routing, labels, clustering by app or directory.
- Deterministic output for snapshot tests; incremental expand and collapse.
- **Done when:** every layout is snapshot-tested, and a 2,000-node graph lays out within the rung 19 target.

### Rung 23. Explorer: browser and components viewer
- **Needs:** 15, 20, 21.
- Multi-repo workspace; file tree; fuzzy file and symbol finder; source viewer with highlighting, line numbers, folding, go to definition, find references, hover with docs and specs, breadcrumbs, outline.
- **Components viewer:** one page per component with signature, docs, specs, callers and callees, implemented behaviours, tests that reference it, and git blame and history (through rung 2).
- Search: full-text and symbol, with filters by app, kind and path.
- **Done when:** every benchmark query resolves through the UI, and navigation is fully keyboard-driven.

### Rung 24. Explorer: visualizations
- **Needs:** 22, 23.
- Call graph explorer (expand on click, focus mode); module dependency graph; application and supervision tree from code; **live** process and supervision view of a running node (ours or a connected one); impact view (what a change to this component reaches); git churn heatmap and size treemap; diff-in-context for agent changes.
- Pan and zoom through one small documented JS hook (D6); every view exportable as SVG.
- **Done when:** each view renders on the fixtures, is snapshot-tested, and links back to the components viewer.

### Rung 25. Summaries and embeddings
- **Needs:** 7, 19, 20.
- Dataflow summarizer (a function as soon as its callees are summarized); embeddings contract (OpenAI-compatible `/v1/embeddings` or a local server), adopted only if the benchmark beats BM25.

### Rung 26. Language-server plugins
- **Needs:** 2, 3, 20.
- LSP client over stdio (JSON-RPC) as plugins for non-BEAM languages: symbols, definitions, references, `callHierarchy`; edges marked with their source and confidence. No hand-written parsers.
- **Done when:** one non-BEAM fixture repo is navigable through an installed language server on each OS.

### Rung 27. Desktop shell
- **Needs:** 23.
- A native window through OTP `wx` with `wxWebView` hosting the local explorer and console; menu, file-open dialog, tray icon; falls back to the system browser when `wx` or a web view is unavailable on a platform.
- **Done when:** the window opens the explorer on Windows, and macOS and Linux either open it or fall back cleanly.

## Milestone 5: grow the factory

Measurement, retrospective loop, signals, triage, delegation, digest, routines, idle upkeep (AN-14, AN-17 to AN-31), each only when a real need appears.

## Milestone 6: packaging

### Rung 28. Releases and background running
- **Needs:** 13, 16, 23.
- `mix release` per OS; per-user background mode by default (scheduled task or foreground supervisor on Windows, launchd user agent, systemd user unit); remote agent placement is not planned.
- **Done when:** a release installs and starts in the background on each OS and serves the console and explorer.

## Open items

- Choose the JSON Schema dialect (rung 3).
- Whether `jsv` and `ex_mcp` pass the dependency audit and interoperability tests.
- First non-BEAM language for rung 26, from real demand.
- `wx` availability in the macOS and Linux OTP builds installed by `setup-beam.sh` (rung 27).
