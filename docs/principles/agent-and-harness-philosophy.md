# Agent and Harness Engineering Philosophy

This document defines the binding engineering philosophy, mandatory harness invariants, and pre-deployment verification gates for `agent_builder` (`ab_agent`, `ab_tools`, `ab_provider`, `ab_harness`, `ab_observe`, and `ab_factory`).

It is grounded in two inputs:
1. Production research and engineering literature from Microsoft (AutoGen 0.4, Magentic-One, TaskWeaver, AutoDev, Copilot Coding Agent, AI Red Team Taxonomy), Google / DeepMind (ReAct, Reflexion, DeepMind Self-Correction, ADK, Gemini CLI, Context Engineering, Science of Scaling Agent Systems), Anthropic (Building Effective Agents, Writing Effective Tools, Effective Context Engineering, Long-Running Harnesses, Demystifying Evals, Claude Code), OpenAI (Codex Agent Loop, Harness Engineering, `apply_patch`, SWE-bench Verified), Cognition, Manus, Factory.ai, LangChain, Vercel, Princeton SWE-agent (ACI), OpenHands, Aider, OpenCode, and the MAST failure taxonomy.
2. Forensic postmortem evidence from our 10-issue `microsoft/markitdown` parallel experiment, where `opencode` went 5/5 (100% resolve, $0.009 total, 91.1% cache hit) while our native `AB.Agent` went 0/5 on the exact same DeepSeek model despite 100% of unit tests passing.

---

## 1. Core Philosophy: Agent = Model + Harness

Holding the model constant and fixing only the harness routinely produces +10 to +20 percentage point jumps in real-world resolve rates (for example, Princeton SWE-agent +7 to +11 points from ACI alone; LangChain +13.7 points on Terminal-Bench 2.0; Vercel 80% to 100% reliability at 3.5x speed by replacing 18 bespoke tools with files and shell).

The MAST study (1,600+ real agent traces) proved that **nearly 70% of real-world agent failures are architectural and verification failures** (44.2% system design, 23.5% verification), not model intelligence. Upgrading the model will never fix a broken harness.

Treat the harness as versioned, performance-critical, test-gated infrastructure. Every real-world failure must become either a deterministic harness guardrail or a permanent regression test.

---

## 2. The Ten Non-Negotiable Harness Invariants

### Invariant 1: Recoverable Tool Failures Never Brick a Run
A tool timeout, output size ceiling, edit mismatch, schema validation error, or non-zero exit code is **normal environment feedback**, not a fatal crash.
- Return structured, bounded, actionable error text to the model so it can adapt on the next turn (for example, narrowing a test command or re-reading a file range).
- Reserve permanent operator holds (`:tool_outcome_unknown`, `:model_outcome_unknown`) strictly for truly unconfirmed destructive side effects or unrecoverable storage corruption, never for a noisy `pytest` run or a timed-out read/test command.
- **What broke in `AB.Agent`:** `AB.Tools.Native.Shell` returned `{:error, {:unknown_effect, reason}}` on any timeout or >256 KiB output, and `AB.Agent.Engine` immediately terminated the entire run with `:tool_outcome_unknown` (killing `#2762` after it had already written a passing fix and `#2964` at turn 22).

### Invariant 2: Design the Agent-Computer Interface (ACI) for Models, Not Humans
Models fail dramatically on high-friction, opaque tool contracts. Spend as much engineering effort on tool ergonomics and error messages as on prompts.
- **Line-numbered windowed reads:** `read_file` must return plain, line-numbered text (100 to 250 lines per window) with explicit total-line and truncation markers, never raw JSON-escaped strings without line numbers.
- **Low-friction, safe edits:** Do not require a 71-character `sha256:` hash on every edit. Prefer exact-match `old_string`/`new_string` or content-anchored unified diffs (`apply_patch`) / short line hashes (`hashline`), with an automatic freshness check and clear mismatch context on failure.
- **No silent or opaque truncation:** Never silently truncate tool outputs or collapse oversized outputs into generic messages. State explicitly that output was truncated, how many bytes/lines were omitted, and how to fetch the rest (head+tail truncation with offset/line-range hints).
- **Actionable validation errors:** Never strip JSON Schema validation errors to `:schema_validation_failed`. Tell the model the exact field name, expected type, and valid example.
- **Eliminate conflicting toy tools:** Remove low-limit duplicate tools (`write_file` and `list_files` with 1,500-byte caps) that collide with real file tools (`edit_file`, `create_file`, `search`).
- **What broke in `AB.Agent`:** `AB.Tools.dispatch` checked 64 KiB on a 2x-duplicated message tuple (breaking any tool output >32 KiB into `"Tool did not return a usable result."`); `read_file` had no line numbers; `edit_file` demanded 71-char SHA-256 hashes; `write_file`/`list_files` failed at 1,500 bytes; JSV errors were stripped to `:schema_validation_failed`.

### Invariant 3: Real-World Shell Ergonomics Without Compromising Safety
Coding agents spend 30% to 50% of their turns running tests, linters, and git commands.
- Provide non-interactive defaults (`PAGER=cat`, `GIT_PAGER=cat`, `CI=true`, `TERM=dumb`).
- Default `cwd` to the worktree root when omitted rather than rejecting the call.
- Preserve language toolchain environment variables (`PATH`, `MIX_HOME`, `HEX_HOME`, `VIRTUAL_ENV`, `PYTHONPATH`, `CARGO_HOME`, `GOPATH`, `JAVA_HOME`, `NVM_DIR`, `SSL_CERT_FILE`, etc.) while still stripping secrets and proxy hijack vars.
- Support cross-platform Windows batch/cmd arguments safely (do not reject `=`, quotes, spaces, or backslashes in `mix test --only=foo` or `pytest -k "not slow"`).
- Support bounded shell commands with explicit timeout, head+tail output capture, and clean process-group teardown on timeout that returns partial output plus a timeout notice to the model.
- **What broke in `AB.Agent`:** `env_mode: :clean` stripped toolchain env vars; no default `cwd`; strict no-shell argv friction caused 21 shell calls and 7 `exit_code: 5` failures on `#2977`; Windows `@safe_batch_argument` rejects `=`, spaces, and quotes.

### Invariant 4: Context Engineering and KV-Cache Prefix Stability
Context is a finite attention budget, and prompt-cache hit rate is the top driver of latency and cost (90%+ cache hit cuts input cost by ~10x).
- **Strictly append-only prefix:** System prompt, tool schemas, and repository instructions must remain byte-identical across turns and runs.
- **Zero random tokens in cached prefixes:** Never put random nonces (`Untrusted.wrap` random nonces) or dynamic timestamps in `AGENTS.md`, system instructions, or static tool definitions. Use deterministic delimiters or per-run static boundaries that do not invalidate cross-run prefixes.
- **Never prepend compaction summaries before `base`:** Compaction summaries must sit after the static system/tool prefix so prefix caching stays intact.
- **Surgical tool-output pruning before full compaction:** Trim or offload stale, large tool outputs from older turns to files (keeping a compact pointer) before triggering full summarization.
- **Structured anchored compaction at ~70% capacity:** Preserve a rigid schema (goal, modified files, verified facts, failed attempts, next step) rather than regenerating free-text prose or dropping all but 1 turn. Never kill a run if a summary is slightly long; truncate or retry compaction cleanly.
- **Keep errors in context:** Retain failed tool calls and error messages in recent history so the model does not repeat the same mistake.
- **Default system prompt for all callers:** Every programmatic caller (`ab_factory`, `ab_harness`, `ab_team`) must receive a concise, right-altitude default system prompt describing the worktree, OS, available tools, and verification discipline.
- **What broke in `AB.Agent`:** `AB.Agent.PrefixCache` was 100% dead code; `Untrusted.wrap` injected random nonces into `AGENTS.md` and every tool result; `engine.ex` prepended compaction summaries before `snapshot["base"]`; `system_prompt` defaulted to `nil`; stale 12-17 KB tool outputs bloated context to ~600k tokens per issue (10x OpenCode).

### Invariant 5: Pre-Execution Loop Detection and Hard Resource Bounds
Step repetition is the #1 failure mode in the MAST taxonomy (15.7% of all failures).
- **Pre-execution loop detector (Gemini CLI / OpenCode `doom_loop` / LangChain pattern):** Hash `(tool_name, normalized_args)` over a rolling window and track per-file edit counts. When the model repeats the same failing call or edits the same file 3+ times without progress, intercept before execution and inject a corrective observation forcing a strategy change.
- **Composable termination bounds (AutoGen 0.4 pattern):** Combine hard turn, token, wall-clock, and cost limits with graceful final-summary wrap-up rather than abrupt mid-edit cutoffs.
- **Sensible default budgets:** Default `max_turns` should be 48 to 60 for real repository tasks (with loop detection preventing runaway thrashing), not 32 without loop protection.
- **Adequate BEAM process heap limits:** Size `Server` and step-worker `max_heap_size` for realistic multi-turn snapshots and HTTP JSON encoding (for example 64 to 128 MB, not 12 to 16 MB) so memory limits catch true leaks rather than killing normal 20-turn runs.

### Invariant 6: Resilient Provider Protocol and Retry Handling
Real OpenAI-compatible gateways (OpenRouter, DeepSeek, Qwen, local vLLM) deviate from idealized OpenAI specs.
- **Tolerant SSE decoding:** Ignore non-choice metadata/usage chunks, treat empty string `""` for `id`/`name` on tool continuation chunks as continuation, allow `arguments: ""` for zero-arg tool calls, ignore empty `"usage": {}` chunks, and never crash when `cached_tokens > prompt_tokens` on upstream providers that report uncached prompt tokens separately.
- **Graceful stop-reason handling:** Treat `stop == :end_turn` with non-empty `tool_calls` as tool execution; handle `stop == :max_tokens` with automatic continuation instead of fatal `:incomplete_turn`.
- **Transient retry with backoff:** Retry HTTP 429, 500, 502, 503, 529, and transient transport drops with exponential backoff on single-gateway runs too (not only multi-gateway failover).
- **Realistic failover timeouts:** Secondary failover targets need realistic turn timeouts (60 to 120s), not 20s.
- **Honest cost accounting:** Wire OpenRouter `provider_reported_cost` (converted to nano-USD) into `AB.Agent.Engine` and `AB.Provider.Usage` when no local price table is configured; never drop it in telemetry.

### Invariant 7: External Grounding for All Self-Correction and Verification
Google DeepMind proved that intrinsic self-correction (asking an LLM to double-check itself without external evidence) degrades accuracy.
- Every retry or reflection step must include deterministic external evidence (test failure output, compiler/linter diagnostics, git diff, exit code).
- Grade final success by hard environment state (`AB.Factory.Proof` running the repo's real test/check command), never by the model's self-reported text summary.
- Add pre-completion verification checks: before accepting completion, verify that edits were made and the configured check command actually ran and passed.

### Invariant 8: Single-Threaded Core Writer, Isolated Read/Verify Subagents
Google's *Science of Scaling Agent Systems* (arXiv:2512.08296) and Cognition's production findings show that multi-agent coordination degrades sequential coding tasks by 39% to 70% and amplifies errors up to 17.2x without centralized verification.
- Keep all file mutations for one issue single-threaded in one primary agent loop.
- Use `AB.Agent.Subagent` (once wired as a real tool) strictly as a read-only exploration, search, or verification worker that returns a concise distilled summary.
- Run parallelism **across independent issues** in isolated git worktrees (as `mix ab.experiment` does), not parallel writers on the same worktree.

### Invariant 9: Full-Fidelity, Crash-Safe Observability
If a run times out or crashes, observability must tell you *exactly* what happened up to the millisecond it stopped.
- Track and expose separate `input_tokens`, `output_tokens`, `reasoning_tokens`, `cache_read_tokens`, `cache_write_tokens`, `cache_hit_ratio`, and `cost_usd` in `AB.Agent` snapshots, `AB.Agent.Result`, `AB.Harness.Result`, and `AB.Observe.Recorder`.
- Emit per-turn and per-tool `:telemetry` events incrementally (with actual tool names, durations, byte sizes, and error tags) so a timeout never reports `0 steps / 0 tokens`.
- Keep durable journal snapshots inspectable via a built-in CLI/Mix inspector (`mix ab.inspect <run_id>`) so postmortems take seconds, not custom scripts.

### Invariant 10: No Dead Code Masquerading as Shipped Capability
A module that only passes isolated unit tests and is never called by the runtime loop is not shipped.
- Every feature module (`PrefixCache`, `Subagent`, `Usage.cache_hit_ratio/1`, `Recorder`) must have an integration test that exercises it **through the live `AB.Agent.Engine` / `AB.Harness` path**.

---

## 3. Mandatory Pre-Flight Checklist (So We Never Discover Harness Bugs in Live Testing Again)

Every change to `ab_agent`, `ab_tools`, `ab_provider`, or `ab_harness` must pass **all three layers** of verification before being considered ready for real-world deployment.

### Layer 1: Deterministic Harness Integration Gates (Runs on Every PR, Zero LLM Cost)
These tests MUST execute through `AB.Agent.start/1` and `AB.Harness.run/3` (not isolated helper unit tests):
- [ ] **Large file read (>64 KiB and >500 lines):** Verify `read_file` returns line-numbered windowed output with explicit truncation/range metadata and never triggers `"Tool did not return a usable result."`.
- [ ] **Noisy shell output (>512 KiB stdout+stderr):** Verify `shell` returns head+tail truncated output with omission notice and exit status, and the agent continues cleanly (never `:tool_outcome_unknown`).
- [ ] **Shell timeout recovery:** Verify a hanging command is killed cleanly, returns partial output + timeout message to the model, and the agent recovers on the next turn.
- [ ] **Real toolchain execution (cross-platform):** Verify `shell` runs a real command with arguments containing `=`, spaces, and quotes on both POSIX and Windows (including `.bat`/`.cmd` shims) and preserves toolchain env vars while blocking secret env vars.
- [ ] **Edit ergonomics and mismatch recovery:** Verify `edit_file` succeeds without a 71-char hash requirement (or with ergonomic anchor matching), rejects stale/mismatched edits with clear context, and allows recovery on the next turn.
- [ ] **Actionable schema error test:** Send malformed tool arguments (missing required field, wrong type, unknown property) and assert the model receives the exact field name and error reason, not bare `:schema_validation_failed`.
- [ ] **Loop detection test:** Script a mock model that repeats the same failing tool call 4 times; assert the harness intercepts before execution and injects a loop-break observation.
- [ ] **OpenRouter / gateway SSE quirk replay:** Replay recorded real-world SSE quirks (`""` id/name continuation chunks, `arguments: ""`, `usage: %{}`, usage-only chunks without `choices`, `cached_tokens > prompt_tokens`, `finish_reason: "stop"` with `tool_calls`, `stop_reason: :max_tokens`, and OpenRouter `cost` field) and assert zero `Turn.malformed()` crashes and accurate `cost_nano_usd` + `cache_read_tokens`.
- [ ] **Transient provider retry test:** Inject HTTP 429, 500, 502, 503, 529, and mid-stream socket drops on a single-gateway run; assert retry with backoff succeeds instead of immediately aborting.
- [ ] **Prompt prefix stability test:** Capture turn 1..N requests emitted by `AB.Agent.Engine` (including across a compaction boundary and across two separate runs on the same repo); assert system prompt + tool definitions + base instructions are byte-identical (no random nonces, no prepended summary before `base`).
- [ ] **Compaction continuation probe:** Trigger compaction on a 15-turn run with modified files and an active error; assert the post-compaction state retains the goal, modified file list, and error context without crashing on summary length.
- [ ] **Memory and heap stress test:** Run a 25-turn mock agent loop with realistic 20 KiB tool outputs under production `max_heap_size` settings; assert zero heap kills and clean completion.
- [ ] **Observability completeness test:** Cancel/timeout an in-flight `AB.Agent` run after 3 turns; assert `AB.Observe.Recorder` and `AB.Harness.Result` still report exact steps, tool names, token breakdown (`input`, `output`, `cache_read`), and `cost_usd` > 0.

### Layer 2: Synthetic Fault-Injection & Chaos Suite (Pre-Merge / Nightly)
- [ ] Mid-stream JSON truncation of tool call arguments -> structured truncation error returned to model.
- [ ] 50,000-line grep/search output flood -> bounded response with pagination hint, context stays under budget.
- [ ] Parallel worktree isolation -> 2+ concurrent `AB.Agent` runs with isolated journals and `run_id`-scoped telemetry never cross-contaminate.
- [ ] Process crash + journal resume -> killing a worker mid-run recovers cleanly without corrupting the journal.

### Layer 3: Live Golden Benchmark Gate (Before Calling Any Harness Ready)
- [ ] Run a matched 5 to 10 issue real-repo suite (such as `microsoft/markitdown` via `mix ab.experiment`) comparing `native` vs a pinned reference harness (`opencode`) on the **exact same model**.
- [ ] Track and gate on:
  - **Resolve rate** (`pass@1` and `pass^3` on a core subset)
  - **Median and p95 turns per issue** (catch thrashing)
  - **Total tokens and prompt-cache hit ratio** (target >= 75% cache hit on multi-turn runs; catch context bloat immediately)
  - **Cost per resolved issue**
  - **Zero `:tool_outcome_unknown`, `:incomplete_turn`, or `Turn.malformed()` failures**
- [ ] Inspect transcripts for every non-passing issue and classify failures using the MAST + ACI taxonomy before touching prompts.

---

## 4. Prioritized Fix Order for `AB.Agent` (Derived Directly From Audit + Research)

1. **P0 (Run-Killers):** Make shell timeouts and output limits recoverable tool results (head+tail truncation + timeout notice) instead of `:tool_outcome_unknown`; fix `AB.Tools.dispatch` 2x-size 32 KiB trap; raise `Server` / step-worker `max_heap_size`; handle `stop == :end_turn` with tool calls and `stop == :max_tokens` continuation.
2. **P0 (Tool Ergonomics & ACI):** Remove toy `write_file`/`list_files` (1,500-byte limits); add line numbers to `read_file` plain output; make `edit_file` ergonomic without mandatory 71-char SHA-256 hash; return full JSV field-level validation errors; default `shell` `cwd` to worktree root, preserve toolchain env vars, and fix Windows `.bat`/`.cmd` arg restrictions.
3. **P1 (Provider & Cost/Cache):** Fix OpenRouter SSE quirks in `open_ai_compatible.ex`; enable transient 429/5xx retry on single-gateway runs; wire `provider_reported_cost` + `cache_read_tokens` into `AB.Agent.Engine`, `AB.Agent.Result`, and `AB.Harness.Plugins.Native` (emitting per-turn usage telemetry so timeouts never lose data).
4. **P1 (Context, Prefix Cache & Loop Guard):** Remove random nonces from cached static prefixes (`AGENTS.md`, skills); fix compaction to append after `base` with structured schema + stale tool-output pruning; wire `AB.Agent.PrefixCache` and a default system prompt; add pre-execution `doom_loop` detection; raise default `max_turns` to 48-60.
5. **P2 (Permanent Pre-Flight Gate):** Implement all Layer 1 deterministic integration tests in `apps/ab_agent/test/` and `apps/ab_tools/test/`, then re-run the exact 5 `microsoft/markitdown` issues (`#2977`, `#2964`, `#2937`, `#2804`, `#2762`) on `box-c40b62` to verify `native` moves from **0/5** to matching `opencode`.

---

## 5. Competitive Positioning: Outperforming `microsoft/FreeHand` and `pi.dev`

With `#112` through `#117` merged onto `main` (`mode: :freehand`, OpenRouter cache affinity and cost accounting, spillover outputs, self-edited context, multi-hunk edit, bounded output, provider backoff, and shell timeout recovery), `agent_builder` already beats `microsoft/FreeHand` on paired benchmarks (**92.6% vs 74.1%** across 27 tasks; **-25.6% turns** on SWE-bench Verified, `p = 0.00448`; **+40 pp** on Terminal-Bench 2.0 with 0 crashes).

To establish a decisive, lasting upper hand over both **`microsoft/FreeHand`** (`arXiv:2612.02442`) and **`pi.dev`** (`pi-mono` / `@earendil-works/pi-coding-agent`), `agent_builder` adopts their strongest ideas while pressing the structural BEAM/OTP moats neither competitor has:

### What We Adopt From `microsoft/FreeHand` and `pi.dev`
1. **Dual-mode native engine (`:freehand` and `:native`):** Offer both a minimal frontier-model profile (`:freehand`, ~200-word runtime prompt, bash + per-turn runtime meter + auditable self-edited working context) and a structured guided profile (`:native`, multi-hunk edit, windowed reads, strict tool guardrails) selectable per model tier.
2. **Tree-structured sessions and branching (from `pi.dev`):** Add `parent_id` links to durable journal turns so operators and automated recovery loops can branch, fork, and hand off without losing history or polluting active context.
3. **Dual-lane mid-run steering vs follow-up queues (from `pi.dev`):** Allow steering messages between tool completion and the next model call without aborting in-flight tool work, plus queued follow-ups after turn drain.
4. **Prompt-cache discipline (from `pi.dev` and Manus):** Keep static prefixes byte-stable, disable prompt-cache writes on one-off compaction calls, and normalize cross-provider reasoning blocks when switching models or escalating across harnesses.
5. **Turn rivals into Rung 11 plugins:** Wrap both `pi` (`pi --mode rpc`) and `freehand` as optional Rung 11 `AB.Harness` plugins alongside `native`, `opencode`, `claude_code`, `codex`, and `agy`.

### Structural Moats Neither `microsoft/FreeHand` Nor `pi.dev` Has
1. **BEAM/OTP supervision and crash isolation:** One supervised process per agent, stream, tool call, harness, and LiveView session with `max_heap_size` and explicit timeouts. `pi.dev` runs in a single Node/Bun process; `FreeHand` has no supervision tree or orphan process-tree guardian.
2. **Two-phase durable effect-intent journal:** Immutable `disk_log` with `sync/1` at every effect boundary and deterministic boot-time reconciliation. Working-context edits stay auditable without mutating the authoritative log.
3. **First-class native Windows, macOS, and Linux (zero Docker/WSL required):** `FreeHand` requires WSL2 on Windows; `agent_builder` runs natively on all three OSes with pure Erlang/Elixir, Windows AV/file-lock retries, and process-tree reaping.
4. **Security-by-default for unattended runs:** Role-scoped credentials (workers never hold merge or forge-write tokens), secret redaction before any journal write, untrusted-output delimiting, and no auto-execution of untrusted project-local extensions (avoiding `pi.dev` extension trust-boundary pitfalls like CVE-2026-54325).
5. **Long-running multi-harness software factory (Rungs 11, 13, 17, 18, 20-26, M5):**
   - Connect `AB.Harness` directly into `AB.Factory` and `AB.Team` (`AB.Factory.HarnessWorker`) so one overnight fleet can mix `native` (`:freehand` / `:native`), `opencode`, `pi`, `claude_code`, `codex`, and `agy` across parallel isolated worktrees.
   - Automatic cross-harness escalation on stall/failure and SHA-bound cross-family review + pure merge gate (solving Copilot/FreeHand review fatigue).
   - Shared incremental `ab_index` + `ab_lsp` exposed over `ab_mcp` to every attached harness so all workers share structural code graphs instead of re-grepping blind.
   - Unified crash-safe `AB.Observe.Recorder` telemetry comparing resolve rate, `pass^k`, turns, cache hit %, and exact USD cost across every harness in real time.
