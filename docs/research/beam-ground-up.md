# Building it from the ground up on Erlang/Elixir

> **Superseded in part (2026-11-22):** the project is now cross-platform (Windows, macOS, Linux) and pure Erlang/Elixir with no Rust. The Rust helper, Rustler NIF and C-NIF libraries below (exqlite, tree-sitter packages, sqlite_vec) are out. The plan of record is `docs/plan/ladder.md`.

Research notes, 2026-11-22. Constraints: native Windows only, no WSL, no Docker. The three upstream repos are reference material; nothing of theirs is installed or run. Feature IDs refer to `docs/features/tracker.md`.

## 1. What each repo is, at the level of mechanisms

| Repo | Core loop | State it keeps | Invariants it enforces |
| --- | --- | --- | --- |
| andon | A resident dispatcher polls a file ledger, launches one agent per issue in a worktree, runs a gate on the PR, merges or returns the work, and turns owner-only decisions into questions | Ledger files (`issue.yaml`, `questions.yaml`, append-only `log.jsonl`), gate records per head SHA, delegation in `project.json` | Agents never merge; a worker cannot stop without a report; the owner is called only for five decision kinds; tier C changes need the owner |
| ratio | A fixed phase machine per run: ProposeTeam, Plan, Coordinate, FreezePlan, Acknowledge, Work, Review, Publish, then Approved, NeedsRevision or Rejected | 16 SQLite tables (runs, events, messages, budgets, effect_state, checkpoint_blobs, routes, triage_inbox, ...) | Nobody writes before a unanimous ack of the exact plan ID; writes stay inside owned paths; verification gates approval; unknown tool outcomes are never replayed |
| codekb | Parse, build call graph, then summarize functions deepest-first, one call depth at a time, with a thread pool inside each depth and a barrier between depths; each prompt replaces already-summarized callees' source with their cached description | Components, call graph and reverse graph, descriptions, embeddings | A function is summarized only after its callees; refresh re-summarizes changed functions plus callers whose descriptions included them; the last good index stays searchable |

## 2. Mapping mechanisms onto OTP

| Mechanism (source) | OTP / Elixir building block | Why it is better on the BEAM |
| --- | --- | --- |
| One agent per issue or per role (AN-08, RA-01) | One `GenServer` per agent under a `DynamicSupervisor`, named through `Registry` | An agent is a cheap process with its own mailbox and crash boundary; thousands are fine |
| Agent-to-agent messages delivered at request boundaries (RA-09, RA-10) | The agent process's mailbox; drain it between model calls | Ratio built a mailbox, byte budgets and delivery receipts in SQLite. On the BEAM the mailbox is native; we only add persistence and budgets |
| Dispatcher polling the ledger (AN-22) | Event-driven `GenServer`s plus `Phoenix.PubSub`; `Process.send_after` for periodic work | No polling loop or lock files; state changes push events |
| Resume a stalled or provider-killed agent (AN-10, RA-28) | Supervisor restart + rebuild state from the journal in `init/1` | Restart policy is declarative; "let it crash" plus a journal replaces Andon's rewake hooks |
| Run phase machine (RA-02..RA-07) | `:gen_statem` per run | Phases, timeouts and postponed events are first-class; illegal transitions are impossible by construction |
| Task DAG released as predecessors finish (RA-04) | Run process tracks pending predecessors; starts each task as a supervised process when its count hits zero | Dataflow without barriers |
| CodeKB depth-by-depth summarization | Same dataflow scheduler: a function starts as soon as its own callees are summarized; concurrency capped by a token-bucket limiter | Removes CodeKB's per-depth barrier, so one slow function no longer stalls its whole depth |
| Cycles in the call graph (CodeKB `flow_analyzer`) | Strongly connected components via `:digraph_utils.strong_components/1`, summarized as one unit | `:digraph` ships with OTP |
| Budgets and token metering (RA-26, AN-31) | `:counters` / `:atomics` for hot counters, persisted at checkpoints | Lock-free shared counters across all agents |
| Provider retries and circuit breaking (CodeKB `circuit_breaker.py`) | A per-provider process with a breaker; `Task.async_stream` with `max_concurrency` for fan-out | Back-pressure is a process limit, not thread-pool tuning |
| Gate rules (AN-13) | A pure module: rules as data, evaluated with pattern matching | Trivially unit-testable; no I/O in the decision |
| Journal of everything (RA-28, AN-06) | Ecto + SQLite (`ecto_sqlite3`), append-only events plus projections | Already proven on this machine (exqlite NIF compiled natively) |
| Live dashboard, timeline, share links, lamp (RA-29..RA-31, AN-19) | Phoenix LiveView | Replaces Ratio's custom WebSocket, Zstd dictionaries and TUI, and Andon's sidebar mods, with one server-rendered live UI |
| Telemetry, traces (RA-33) | `:telemetry` events, LiveDashboard, optional OpenTelemetry | Built in |
| External compute (Andon ADR-0050, proposed) | Erlang distribution between Windows machines | Nodes cluster natively; a run can start agents on another node |
| Scheduled routines, digests, triage (AN-21, AN-28, AN-30) | Oban with the SQLite Lite engine, or plain timers | Durable jobs survive restarts |

## 3. Layers of the system to build

```text
  Phoenix LiveView console (runs, agents, messages, tools, gate, owner questions)
  ---------------------------------------------------------------------------
  Factory layer      ledger, roles, dispatcher, gate, delegation, owner questions   (from andon)
  Team layer         run state machine, plan/ack, task DAG, mailbox, verdict        (from ratio)
  Knowledge layer    parse, call graph, dataflow summaries, search, impact          (from codekb)
  ---------------------------------------------------------------------------
  Runtime core       agent process, provider clients, tool registry, MCP client and server,
                     process runner, workspace (git worktrees, staging), journal, budgets
  Windows edge       Rust helper: Job Object process trees; tree-sitter via NIF
```

Each layer is usable on its own, and the upper layers only call the ones below. The knowledge layer is exposed to the other layers, and to external agents such as Claude Code and Codex, as an MCP server.

## 4. Build ourselves vs reuse

**Build ourselves (this is the product):** agent process model, run state machine, task DAG scheduler, mailbox persistence, gate, ledger, journal schema, dataflow summarizer, workspace staging, process runner.

| Need | Candidate (Hex, 2026-11-22) | Decision |
| --- | --- | --- |
| HTTP LLM providers | `req_llm` 1.31.0 (2026-11-18): multi-provider, tool calling | Use at the edge behind our own provider behaviour |
| Structured outputs | `instructor_lite` 1.3.0, or JSON Schema through `req_llm` | Evaluate; prefer one path |
| MCP client and server | `ex_mcp` 1.8.1 (2026-10-31), `mcp_elixir_sdk` 1.1.0 (spec 2025-11-25); both do stdio and Streamable HTTP | Use one; it removes Ratio's stdio-only gap (X-01) |
| Persistence | `ecto_sqlite3` 0.26.0 | Use (proven here) |
| Durable jobs | `oban` 2.24.2 with `Oban.Engines.Lite` | Use for routines only; Oban workflows are a paid Pro feature, and our DAG scheduler is core anyway |
| Code parsing | `tree_sitter_language_pack` 1.25.2 (165+ grammars), `treesitter_elixir` 0.1.6 | Verify Windows precompiled binaries; fall back to our own Rustler NIF (`rustler` 0.38.0; Rust 1.96 is installed) |
| Vector search | `sqlite_vec` 0.1.0 (2024-11, stale; Windows load failures reported upstream) | Do not depend on it; start with exact cosine over stored vectors (fine at repo scale), revisit later |
| Agent framework | `jido` 2.4 stable, 3.0.0-beta.3 (2026-11-19) | Study for ideas, do not adopt: the agent runtime is our core and Jido is mid-major-version |
| Claude Code wrapper | `claude_code` 0.36.5 | Study its stream-json handling; own the runner so the Windows Job Object guarantee holds |

## 5. Windows-native rules carried into the design

- Spawn every external program through the Job Object runner, so a BEAM crash never leaves orphaned agents (`System.cmd` and plain Ports do).
- Drive agent CLIs headless over JSON lines (`claude -p --output-format stream-json --input-format stream-json`, `codex exec --json --output-schema`); no PTY.
- Never depend on the BEAM creating symlinks (it gets `eperm` even with Developer Mode).
- Pass code to `mix`/`elixir` through files, not command-line `%` strings; do not truncate their output pipes.
- PowerShell 7 for all scripts.

## 6. Suggested build order

1. **Runtime core:** provider behaviour, one agent process with a tool loop, native tools (read, search, edit, shell through the runner), journal, LiveView console showing one run.
2. **Team layer:** run `:gen_statem`, plan freeze and acks, write ownership, task DAG, mailbox, verification commands, verdict.
3. **Knowledge layer:** parser NIF, call graph, dataflow summarizer, search, impact analysis, MCP server.
4. **Factory layer:** ledger, dispatcher, gate, delegation, owner questions, measurement, retrospective loop.

Inner to outer: each step is useful on its own, and each later step consumes the earlier ones.
