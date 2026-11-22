# Component ladder (v2)

Plan of record, 2026-11-22. Replaces v1 (see git history) after the Codex and agy reviews in `docs/reviews/`. Feature IDs (`AN-`, `RA-`, `CK-`) point to `docs/features/tracker.md`; that tracker is a catalog, not a scope.

## Decisions

| # | Decision | Source |
| --- | --- | --- |
| D1 | Cross-platform: Windows, macOS, Linux. Native on Windows; never WSL or Docker | Owner |
| D2 | Built from the ground up in Erlang/Elixir. No Rust | Owner |
| D3 | Allowed: the official OTP distribution (including `crypto`) and any pure Erlang/Elixir Hex package | Owner, after review |
| D4 | Not allowed: dependencies that ship C/Rust NIFs or Go/Rust binaries (for example exqlite, tree-sitter bindings, sqlite_vec, rustler, esbuild, Tailwind v4, file_system). Rung 0 enforces this | Plan |
| D5 | Any agent harness (Claude Code, Codex, agy, ...) is a plugin. The core works with none installed | Owner |
| D6 | Small OS scripts (PowerShell, `sh`) and browser JavaScript are documented exceptions, kept minimal | Review |
| D7 | Build a thin path end to end first: one issue to one merged PR, on all three OSes, before any breadth | Both reviews |

## Rules for every rung

- A rung depends only on rungs below it. Nothing in milestone 1 depends on the console, MCP, teams or code knowledge.
- A rung is done only when its checks pass in CI on `windows-latest`, `macos-latest` and `ubuntu-latest`.
- Every external effect (process spawn, file publish, model call, PR, merge) is written as an intent before it happens and as an outcome after. After a crash, an intent without an outcome is reconciled or held for the operator; it is never blindly repeated.
- Failure tests are part of done: kill points, malformed input, and OS-specific edge cases, not only the happy path.

## Facts this plan relies on

| Fact | Status |
| --- | --- |
| A child started through a Port is orphaned when `erl.exe` is hard-killed (with its grandchildren) | Measured on Windows |
| A PowerShell guardian that kills tracked trees on stdin EOF cleaned them up in about 0.4 s | Measured on Windows, happy path only |
| `File.rename/2` over an existing file is not atomic on Windows: OTP moves the old file aside first | Codex, from OTP 29.1.2 source |
| The BEAM cannot create symlinks with Developer Mode alone: OTP omits `SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE` | Codex, from OTP 29.1.2 source |
| Elixir 1.20's `JSON` decodes `null` to `nil`; OTP's `:json` decodes it to `:null` | Measured and Codex |
| `disk_log` is durable only after `sync/1`; Mnesia `disc_copies` keeps whole tables in RAM | Both reviews, OTP docs |
| Anthropic has no embeddings API | Both reviews |
| `claude -p` stream-json output needs `--verbose`; `codex exec` reads the prompt from stdin with `-` and is one-shot; `codex app-server` is the long-lived JSON-RPC mode | Both reviews |
| Codex CLI is written in Rust | Codex; acceptable as a plugin under D5 |

---

## Milestone 1: one issue, end to end

Goal: an issue in the ledger becomes a merged PR. One worker in a private worktree, verification bound to the candidate, a durable report, a gate bound to the reviewed head, merge only by the dispatcher. Controlled from the command line.

### Rung 0. Skeleton, CI and policy
- Mix umbrella; `scripts/setup-beam.ps1` plus `setup-beam.sh` for macOS and Linux with the same pinned versions (OTP 29.1.2, Elixir 1.20.5).
- CI matrix on the three OSes: compile with warnings as errors, format check, tests.
- **Release smoke test:** build and boot a minimal `mix release` on each OS.
- **Native-code audit:** a Mix task that fails if any resolved dependency has `c_src/`, a `Makefile` build step, `elixir_make`, `rustler`, or a native binary in `priv/`. Optional dependencies are checked as resolved.
- **Done when:** the empty app, its release and the audit pass on all three runners.

### Rung 1. Platform layer
- OS detection; path normalization; case-insensitive comparison on Windows and default macOS; path containment (no escaping a root through `..` or drive letters).
- Executable resolution with `PATHEXT`. Prefer a real `.exe`; `.bat` and `.cmd` launchers only through individually tested adapters, because batch files do not get native argument semantics. Large or untrusted text (prompts) goes through stdin, never arguments.
- File writes: write a temp file, flush, rename. On Windows the replace step is not atomic, so readers must tolerate a missing file for a moment and boot recovery restores from the temp file. Anything that must be atomic is published as an immutable new file or a git ref (rung 9), not by overwriting.
- No dependence on creating symlinks; existing links are detected and handled explicitly.
- **Done when:** a property suite of path, executable and file operations passes identically on the three OSes, including spaces, Unicode and shell metacharacters in names and arguments.

### Rung 2. Process runner
- Ports with argument lists; streamed stdout as lines or JSON lines; exit status; timeouts; stdin writes; output bounded (keep start and end).
- Tree kill: `taskkill /T /F` on Windows; on Unix each child runs in its own process group and is killed by group.
- **Guardian:** one per node (PowerShell on Windows, `sh` on Unix). The node registers each child before using it; on stdin EOF the guardian kills every registered tree.
- **Boot reaper:** kills a recorded PID only after confirming identity (start time and command line), so PID reuse never kills an unrelated process.
- **Done when:** on all three OSes, a test suite covers: hard kill of the BEAM with child and grandchild; guardian killed first; a crash between spawn and registration; a child whose parent exits early; a detached grandchild. The supported and unsupported cases are documented, not assumed.

### Rung 3. Data and contracts
- Elixir `JSON` at all boundaries (nil, not `:null`); explicit handling of missing versus null fields.
- Sortable time-based IDs; SHA-256 content hashes.
- JSON Schema validation for tool arguments, reports and plugin results. Evaluate `jsv` against the dialect we choose before writing our own.
- Content-addressed blob store on disk for large payloads (transcripts, tool output), referenced by hash.
- **Done when:** schema test cases for the chosen dialect pass, and blobs round-trip and deduplicate.

### Rung 4. Journal and state
- One authoritative append-only log per run (`disk_log`, checksummed records, `sync/1` at every effect boundary).
- Projections rebuilt from the log on boot into ETS; durable indexes in CubDB (pure Elixir), each updated together with its last-applied log sequence.
- Effect intents and outcomes as first-class records; reconciliation on boot.
- Retention: closed runs are compacted and old blobs and worktrees are pruned by policy.
- **Done when:** fault-injection tests kill the BEAM before dispatch, after external success, and before the outcome is synced, and recovery always reaches a correct or operator-held state.

### Rung 5. Observability and test harness
- `:telemetry` events across the stack; structured logs with rotation.
- **Scripted mock provider** that replays recorded model conversations deterministically.
- Fault-injection hooks used by rungs 2, 4, 6 and later.
- Diagnostics commands: check provider, check plugins, check forge, check workspace.
- **Done when:** a full scripted run executes in CI with no network.

### Rung 6. HTTP client
- `Req` (on Finch and Mint) with TLS peer and hostname verification against the OS certificate store; optional compression dependencies left off unless audited.
- Server-Sent Events parser; per-host concurrency and rate limits; circuit breaker.
- Retry policy by request kind: idempotent requests retry with backoff; a billable POST that was interrupted is not retried blindly.
- **Done when:** tests pass for a wrong-host certificate, non-200 responses, SSE events split across chunks, partial tool-call arguments, and a provider error event after HTTP 200.

### Rung 7. Model provider
- A provider behaviour: messages, tools, streaming, reasoning effort, usage.
- First adapter: Anthropic Messages API. Then OpenAI-compatible (Chat Completions and Responses) for any compatible endpoint. Embeddings are a separate contract in milestone 4.
- Token and cost accounting with `:counters`.
- **Done when:** a prompt with one tool round-trip passes against the mock provider in CI and against the live API in a local smoke test.

### Rung 8. Tools and security core
- Tool registry with schemas; per-actor permissions and forbidden tools; every call goes through effect intents.
- Native tools: read with line tags, search (`git ls-files` and `git grep` where available, our own walker otherwise), edit by tag with snapshot checks, create, and shell through rung 2.
- **Security:** untrusted tool output is wrapped in delimiters and labeled as data; secrets are redacted from logs, journals, errors and UI; credentials are scoped by role, and workers never receive merge or forge-write credentials.
- **Done when:** a stale edit is rejected, a forbidden tool is refused, a secret in tool output never reaches the journal unredacted, and an interrupted tool is journaled as unknown.

### Rung 9. Workspace
- Git through the CLI: status, diff, branches, commits.
- One git worktree per issue, pinned to a base commit. Linked worktrees share repository data, so the trust boundary is the OS account plus tool permissions, stated in docs.
- A candidate is an immutable commit. Verification commands run against that commit and produce a receipt bound to its hash.
- Publishing is a conditional ref update (`git update-ref <ref> <new> <expected-old>` locally, lease-protected push remotely), so a changed branch is never overwritten. Unrelated local edits are preserved.
- **Done when:** verification binds to the candidate, publishing refuses when the branch moved, and unrelated local edits survive.

### Rung 10. Native agent engine
- One `GenServer` per agent under a `DynamicSupervisor` and `Registry`; the model and tool loop; context assembly and compaction; budgets; a checkpoint each turn; restart rebuilds from the journal.
- Project instruction loader (`AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md` within a budget) and skill folder discovery.
- Operator controls (pause, resume, guide, stop) through the command line.
- **Done when:** an agent completes a small task in a worktree, is killed mid-run, restarts, and finishes from its checkpoint, using the mock provider in CI.

### Rung 11. Harness plugins
- A plugin behaviour for **worker engines**: input is a brief and a worktree; output is an event stream and a typed result (`completed`, `failed`, `blocked`, `cancelled`, `unknown`) with a report. This contract is separate from the model-provider contract, because harnesses run their own tool loops.
- Plugin discovery, capability declaration, version checks and per-plugin config.
- Built-in plugin: the native engine (rung 10).
- External plugins, each optional: Claude Code (`-p`, `--input-format stream-json --output-format stream-json --verbose`, explicit permission mode), Codex (`exec --json --output-schema -` with the prompt on stdin, or `app-server` for multi-turn), agy (`-p --output-format stream-json`). All run through rung 2 and inside the issue's worktree.
- **Done when:** the same brief runs through the native engine and at least one external plugin, and both produce a schema-valid result. CI uses recorded plugin streams; live plugins are smoke-tested locally.

### Rung 12. Forge adapter
- GitHub first, through `gh` or the REST API over rung 6: open a PR, read checks, comment, merge with the expected head SHA, handle rate limits.
- Forge-write credentials live only with the dispatcher.
- **Done when:** a PR merge is refused when the head moved after review, against a test repository.

### Rung 13. Minimal factory
- Ledger: issues as journaled events; issue lifecycle as a `gen_statem`.
- Dispatcher: takes a ready issue, writes a brief, starts a worker engine plugin in a worktree, collects the result.
- Cross-family review: a second engine from a different model family reviews the PR and returns findings.
- **Gate:** pure rules over paths, sizes and added-line patterns, plus checks and review findings. Approval is bound to the head SHA, the verification receipt and the policy version; any change invalidates it.
- The dispatcher alone merges. A tier C change becomes an owner question with a recommended option.
- Command-line control plane: create issue, list, show, answer question, pause, resume.
- **Milestone 1 done when:** on all three OSes, an issue goes from ledger to merged PR with only the gate deciding; a tier C change stops for the owner; and kill tests at every effect boundary recover correctly.

---

## Milestone 2: watch and connect

### Rung 14. HTTP server
- Bandit and Plug, bound to loopback by default; Host-header check against DNS rebinding; per-session access token.
- **Done when:** requests with a foreign Host header or no token are refused.

### Rung 15. Console
- Phoenix LiveView with its prebuilt JavaScript and plain CSS; no esbuild, Tailwind or `file_system`.
- Runs, transcripts, tool calls, gate decisions, owner questions, budgets, and the same controls as the command line.
- **Done when:** a live run streams to the browser, can be paused from it, and an owner question can be answered from it.

### Rung 16. MCP
- Pin one MCP revision (2026-07-28 at the time of writing) and test against real clients.
- MCP client first (stdio through rung 2, Streamable HTTP through rung 6), then a stdio server, then an HTTP server on rung 14 (loopback with token, or OAuth 2.1 if exposed). Evaluate `ex_mcp` before writing our own protocol layer.
- **Done when:** our client uses a third-party MCP server, and Claude Code and Codex call tools on our server.

## Milestone 3: teams

### Rung 17. Team runtime
- A headless `gen_statem` per run: plan, coordinate, freeze, acknowledge, work, verify, review, verdict. The verdict is evidence for the gate, not a replacement for it.
- Write ownership per worker; a task DAG that starts each task when its predecessors finish; one objection sends the team back to coordination.
- Deferred until a workload needs them: generated teams, review panels, adding workers mid-run, shared memory, specialists.
- **Done when:** two workers with disjoint ownership complete a frozen plan, and an objection is handled.

## Milestone 4: code knowledge (an optional service, never on the factory's critical path)

### Rung 18. Retrieval benchmark
- Named queries with expected symbols on this repo and one external repo; measure accuracy, index size, refresh cost and latency.

### Rung 19. Code index
- Erlang and Elixir through the compiler (`Code.string_to_quoted/2`, `:epp`, `xref` on compiled BEAM files); BM25 search over all files; call graph with a confidence per edge and unresolved edges kept; recursive components collapsed with `digraph_utils`.
- Incremental refresh checked against a full rebuild on fixtures with recursion, renames, deletions and dynamic calls.
- Other languages only on demand, through language-server plugins (rung 11 style) using `callHierarchy`, never hand-written parsers.
- Exposed through the MCP server (rung 16).

### Rung 20. Summaries and embeddings
- Dataflow summarizer: a function is summarized as soon as its callees are.
- Embeddings contract (OpenAI-compatible `/v1/embeddings` or a local server), recording model, dimensions and index version. Adopted only if the benchmark shows a gain over BM25.

## Milestone 5: grow the factory (each item only when a real need appears)

Measurement, retrospective loop, signals intake, triage, delegation, digest, routines, idle upkeep (AN-14 and AN-17 to AN-31).

## Milestone 6: packaging

### Rung 21. Releases and background running
- `mix release` per OS. Default background mode is per-user: a scheduled task or a foreground supervisor on Windows (a `SYSTEM` `erlsrv` service loses the user's PATH, git credentials and CLI logins), a launchd user agent on macOS, a systemd user unit on Linux.
- **Not planned:** remote agent placement across a cluster. Andon's own ADR-0050 rejected it; if builds get heavy, move build and test commands to other machines instead.

## Open items

- Choose the JSON Schema dialect (rung 3).
- Decide whether `jsv` and `ex_mcp` pass the dependency audit and the interoperability tests.
- First non-BEAM language for rung 19, from real demand only.
