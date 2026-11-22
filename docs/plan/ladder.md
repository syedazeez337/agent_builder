# Component ladder

Plan of record, 2026-11-22. Each rung depends only on the rungs below it, and each rung is finished only when its checks pass on Windows, macOS and Linux.

**Rules for every rung**

- Pure Erlang/Elixir. No Rust, no C NIFs, no Go or Rust tool binaries in the build.
- OTP built-ins first: `json`, `httpc` + `ssl`, `crypto`, `public_key`, `disk_log`, `mnesia`, `ets`, `digraph`, `gen_statem`, `inets`.
- External programs (git, agent CLIs, the user's test commands) are run as tools. They are inputs, not dependencies of our code.
- Feature IDs (`AN-`, `RA-`, `CK-`) point to `docs/features/tracker.md`.

## Verified on this machine (Windows 11, OTP 29.1.2, Elixir 1.20.5)

| Check | Result |
| --- | --- |
| `File.rename/2` over an existing file | `:ok`, content replaced |
| OTP `:json` encode and decode | Works. Decodes JSON `null` to `:null`, not `nil` |
| `:crypto.hash(:sha256, ...)` | Works |
| `:httpc` HTTPS with `:ssl`, `verify_peer`, `:public_key.cacerts_get()` | Works with the OS certificate store |
| Child after a clean `System.halt/1` | Exits |
| Child after a hard kill of `erl.exe` | **Orphaned** (`cmd` and its `ping` grandchild kept running) |
| Guardian process (PowerShell script, tracks child PIDs, kills trees on stdin EOF) | **Fixed it**: child and grandchild killed about 0.4 s after the hard kill |

## The ladder (bottom to top)

### Rung 0. Toolchain and project skeleton
- **Builds:** one Mix umbrella; setup scripts per OS (`setup-beam.ps1` exists; add `setup-beam.sh` for macOS and Linux with the same pinned versions); formatter and Credo-free lint via `mix compile --warnings-as-errors`; CI matrix on GitHub Actions for `windows-latest`, `macos-latest`, `ubuntu-latest`.
- **Done when:** an empty app compiles and its test passes on all three runners.

### Rung 1. Platform layer
- **Builds:** OS detection; path normalization and case-insensitive comparison (Windows, default macOS); executable resolution (`.exe`, `.cmd`, `.bat`, `PATHEXT`); line endings; atomic file writes (write temp, then rename); file locks tolerant of Windows sharing rules; no symlinks (the BEAM gets `eperm` on Windows).
- **Built from:** `:os`, `File`, `Path`, `System`.
- **Done when:** a property test suite of path and file operations passes identically on the three OSes.

### Rung 2. Process runner
- **Builds:** spawn programs through Ports with argument lists (never shell strings); stream stdout as lines or JSON lines; exit status; timeouts; stdin writes; tree kill (`taskkill /T /F` on Windows, process-tree walk with `kill` on Unix); the **guardian** (one per node, written in the OS shell: PowerShell on Windows, `sh` on Unix) that kills every tracked tree when the BEAM dies; a boot-time reaper for PIDs recorded in the journal.
- **Built from:** `Port`, `:os`, rung 1.
- **Realizes:** RA-19 (bounded shell), Windows/Unix orphan safety.
- **Done when:** hard-killing the BEAM leaves no child or grandchild alive, on all three OSes.

### Rung 3. Data foundations
- **Builds:** JSON helpers over OTP `:json` (`:null` handling, pretty printing); content hashing; IDs (sortable, time-based); a JSON Schema validator for the subset we use (types, required, enum, pattern, items, properties, additionalProperties).
- **Built from:** `:json`, `:crypto`, `:re`.
- **Realizes:** AN-32 (schema-checked contracts), structured tool arguments.
- **Done when:** the validator passes a vendored set of JSON Schema test cases for the supported keywords.

### Rung 4. Journal and storage
- **Builds:** append-only event journal per run (`disk_log`, crash-safe, replayable); projections in Mnesia `disc_copies` tables; schema versions and migrations; checkpoint and replay; export.
- **Built from:** `disk_log`, `mnesia`, `ets`.
- **Realizes:** RA-28 (journal, resume, fork), AN-06 (ledger as events).
- **Done when:** kill the BEAM mid-write, restart, replay, and every projection matches.

### Rung 5. HTTP client and streaming
- **Builds:** HTTPS requests with certificate verification; streaming responses; Server-Sent Events parser; retries with backoff and jitter; per-host concurrency and rate limits; circuit breaker.
- **Built from:** `httpc` (`{:stream, ...}` async mode), `ssl`, `public_key`.
- **Done when:** an SSE stream from a local test server is parsed incrementally and the breaker opens and recovers in tests.

### Rung 6. Model providers
- **Builds:** a provider behaviour; adapters for the Anthropic Messages API and OpenAI-compatible Chat Completions and Responses (tool calls, streaming, reasoning effort, usage); CLI-agent adapters for `claude -p --output-format stream-json --input-format stream-json` and `codex exec --json --output-schema` on top of rung 2; token and cost accounting.
- **Built from:** rungs 2, 3, 5.
- **Realizes:** RA-24 (any provider, per-role models), AN-08 (agent CLIs as profiles).
- **Done when:** one prompt with one tool call round-trips through each adapter, against recorded fixtures in CI and a live smoke test locally.

### Rung 7. Tool system
- **Builds:** tool registry with schemas; per-actor permissions and forbidden tools; effect tracking (a call with an unknown outcome is never replayed); native tools: read with line tags, search, find, edit by tag with snapshot checks, create, shell through rung 2; output bounding (keep start and end).
- **Built from:** rungs 1, 2, 3, 4.
- **Realizes:** RA-17, RA-18, RA-19, RA-20.
- **Done when:** a stale edit is rejected, a forbidden tool is refused, and an interrupted tool is journaled as unknown.

### Rung 8. Agent process
- **Builds:** one `GenServer` per agent under a `DynamicSupervisor` and `Registry`; the model-tool loop; context assembly and compaction; mailbox drained at request boundaries; budgets with `:counters`; checkpoint each turn; restart rebuilds state from the journal; operator controls (pause, resume, guide, stop).
- **Built from:** rungs 4, 6, 7.
- **Realizes:** RA-09, RA-14, RA-25, RA-26, AN-10.
- **Done when:** an agent completes a small task, is killed mid-run, restarts, and finishes from its checkpoint.

### Rung 9. MCP
- **Builds:** JSON-RPC 2.0; MCP client over stdio (rung 2) and Streamable HTTP (rung 5); MCP server over stdio and HTTP; tool policy (allowlist, deny list, inspection-only tools); progressive tool discovery.
- **Built from:** rungs 2, 3, 5, 7, and rung 10's HTTP server for the server side.
- **Realizes:** RA-21, CK-11, closes gap X-01.
- **Done when:** our client talks to a real third-party MCP server, and Claude Code and Codex can call tools on our server.

### Rung 10. Web console
- **Builds:** HTTP server, WebSocket or SSE live updates, run timeline, agent transcripts, tool calls with arguments and results, budgets, operator controls, read-only share links. Plain CSS and hand-written JS; no Tailwind (v4 has a Rust engine) and no esbuild (Go).
- **Built from:** either Phoenix LiveView (pure Elixir) or OTP `inets` `httpd` plus our own SSE. Decision pending (see open questions).
- **Realizes:** RA-29, RA-30, AN-19, AN-20.
- **Done when:** a live run streams to the browser and can be paused from it.

### Rung 11. Workspace
- **Builds:** git through the CLI (status, diff, worktrees, branches, commits); staged publication (private worker copies, ownership-checked deltas, candidate merge, SHA-256 receipt, digest-matched publish that keeps unrelated local edits); verification commands bound to a candidate.
- **Built from:** rungs 1, 2, 3, 4.
- **Realizes:** RA-15, RA-16, AN-09.
- **Done when:** two workers edit disjoint paths, verification runs on the merged candidate, and publish refuses a stale digest.

### Rung 12. Team runtime
- **Builds:** run state machine (`gen_statem`): propose team, plan, coordinate, freeze, acknowledge, work, review, publish, verdict; write ownership; task DAG scheduler that starts a task as soon as its predecessors finish; stakeholders and broadcast replies; shared memory with evidence hashes; specialists and background jobs; add a worker mid-run.
- **Built from:** rungs 8, 10, 11.
- **Realizes:** RA-01 to RA-13.
- **Done when:** a three-worker DAG run reaches an approved verdict with verification, and one objection sends the team back to coordination.

### Rung 13. Code knowledge
- **Builds:** source ingestion with exclusions; parsers: Erlang and Elixir through the compiler's own tokenizers and parsers (`:erl_scan`, `:epp`, `Code.string_to_quoted/2`), other languages through our own lexers and declaration and call recognizers per language (starting with the languages we need), with an optional LSP client for any language server installed on the machine; symbol table; call graph and cycles (`digraph`, `digraph_utils:strong_components/1`); dataflow summarizer (a function is summarized as soon as its callees are); embeddings through rung 6; search: BM25 inverted index plus exact cosine similarity; impact analysis; incremental refresh; overviews; exposed through the MCP server.
- **Built from:** rungs 4, 6, 9.
- **Realizes:** CK-01 to CK-12, CK-19, CK-21.
- **Done when:** on this repo and one external repo, search by intent finds the right function, and a one-file change re-summarizes only that function and its callers.

### Rung 14. Factory
- **Builds:** ledger and issue lifecycle (`gen_statem`); roles (chief of staff, workers, reviewers); dispatcher as event-driven processes; cross-family review; gate rules engine (pure functions over paths, sizes and added-line patterns); delegation; owner questions with recommended options; signals intake; triage; measurement; retrospective loop; digest; routines.
- **Built from:** rungs 11, 12, 13.
- **Realizes:** AN-06 to AN-31.
- **Done when:** an issue goes from ledger to merged PR with only the gate deciding, and a tier C change stops for the owner.

### Rung 15. Packaging and distribution
- **Builds:** `mix release` per OS; run as a service (Windows service through `erlsrv`, launchd on macOS, systemd on Linux); clustering across machines with Erlang distribution and TLS; remote agent placement.
- **Built from:** everything below.
- **Realizes:** AN-03 (one-step upgrades), Andon ADR-0050 (external compute).
- **Done when:** a release installs as a service on each OS, and a run on one machine starts an agent on another.

## Hardest rungs

1. **Rung 13 parsers.** Without tree-sitter, every non-BEAM language needs its own lexer and recognizers. Start narrow (the languages actually in our repos) and accept approximate call graphs, or lean on installed language servers.
2. **Rung 2 on macOS and Linux.** The guardian design is proven on Windows only; Unix needs the same tests in CI.
3. **Rung 10 without a CSS/JS toolchain.** Fine for an operator console; plain CSS and a small hand-written JS client.

## Open questions for the owner

1. **Pure-BEAM Hex packages.** Are pure Erlang/Elixir libraries (Phoenix, LiveView, Bandit, Plug, Mint) allowed, or is it OTP only? Recommendation: allow pure-BEAM packages, forbid anything with native code.
2. **Parser scope for rung 13.** Which languages first? Recommendation: Elixir and Erlang (free through the compiler), then the next language the owner's projects use most.
