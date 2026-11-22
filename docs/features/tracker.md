# Feature tracker

Ideas taken from the three upstream projects in `resources/` (commits pinned in `resources.lock`). Each row is one feature we could reuse, adapt or skip.

**Status values:** `Not started`, `Evaluating`, `Adopt`, `Adapt`, `Skip`, `Done`.
**Priority values:** `P0` (core), `P1` (soon), `P2` (later), `-` (not set).

Source paths are relative to `resources/<project>/`. "Roadmap" means the upstream project plans it but has not shipped it.

## Summary

| Prefix | Project | Layer | Rows |
| --- | --- | --- | --- |
| AN | andon | Outer loop: issue ledger, roles, gate, merge, improvement | 37 |
| RA | ratio | Inner loop: one task run by a coordinated agent team | 35 |
| CK | codekb | Context: cross-repo code understanding over MCP | 30 |

## Andon (AN)

### Factory structure

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-01 | Cell per trust boundary | One long-lived container per client or hobby. Files, credentials and logins never mix between cells. | `README.md`, `docs/adr/0005-cell-repo.md` | Not started | - | |
| AN-02 | Cell repo as the root | The cell's root is a git repo holding projects, wiki, cell instructions and client repo clones (`.ghq/`). Rebuildable from a clone. | `docs/adr/0005-cell-repo.md`, `docs/adr/0004-project-layout.md` | Not started | - | |
| AN-03 | Image carries the tools | Agent CLIs, terminals, Playwright and Andon itself ship in the base image. Upgrading every cell is one PR that bumps `FROM`. | `image/`, `docs/image.md` | Not started | - | |
| AN-04 | Init, bootstrap, boot | `andon init` scaffolds a cell; `bin/bootstrap` builds and starts it; `andon boot` generates settings, profiles, skill links, repo trust and git authors idempotently. | `internal/plantinit/`, `internal/boot/`, `init/` | Not started | - | |
| AN-05 | Apply package without rebuild | Push a development build of the package into a running cell, with version and drift detection (`andon version`). | `docs/adr/0027-apply-package-without-rebuild.md`, `internal/pkgversion/` | Not started | - | |

### Ledger and roles

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-06 | File-based issue ledger | `kanban` CLI over plain files: `issue.yaml`, `brief.md`, `report.md`, `library/`, `questions.yaml`, append-only `log.jsonl`, routines. | `docs/ledger.md`, `cmd/kanban/` | Not started | - | |
| AN-07 | Role split | Chief Engineer (spec and design with the owner, outputs ADR PRs), Chief of Staff (cuts briefs, launches, accepts work), workers, reviewers, dispatcher, Advisor. | `docs/design.md` §1.8, `package/skills/` | Not started | - | |
| AN-08 | Profiles as launch templates | Each agent type is a markdown file with `command` and `resume`. Routes work by kind: Opus for surgery on existing code, Codex for new modules, Sonnet for small fixed-shape work, Fable for design. Cells can override. | `package/templates/*.md` | Not started | - | Natural plug-in point for other engines |
| AN-09 | Per-issue worktree and terminal | Each issue gets its own git worktree and its own terminal space. | `docs/adr/0003-task-spaces.md`, `docs/adr/0012-resume-and-worktree-home.md` | Not started | - | |
| AN-10 | Resume stalled sessions | Session IDs persist so a stopped worker restarts with `resume` instead of starting over. | `docs/adr/0012-resume-and-worktree-home.md`, `package/templates/` | Not started | - | |
| AN-11 | Issue types | Survey, fix and decide are separate issue types. Survey issues deliver `candidates.json` instead of a PR. | `docs/adr/0006-survey-fix-decide.md`, `schema/candidates.schema.json` | Not started | - | |

### Review, gate and merge

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-12 | Cross-family review | Work by Claude is reviewed by Codex and the reverse, with fallback when one is unavailable. Findings carry `must_fix`. | `package/skills/independent-review/`, `internal/dispatcher/fallback*.go`, `schema/findings.schema.json` | Not started | - | |
| AN-13 | Rule-based gate | Tiers A/B/C from path globs, size thresholds and dangerous added-line patterns. Waits for CI. Outcomes: approve, fix, needs_human, wait. Writes a commit status, a PR comment and a record per head SHA. | `package/gate.json`, `internal/gate/` | Not started | - | |
| AN-14 | Delegation | The owner grants, narrows or revokes scopes (merge tier, issue list, expiry date) with evidence; commits are authored by the owner and verified. Merges inside the delegation happen without the owner. | `internal/delegate/`, `docs/adr/0041-delegation-cap-out-of-command.md` | Not started | - | |
| AN-15 | Merge is denied to agents | Managed settings deny `gh pr merge` and owner files to agents; only the dispatcher merges, using `--match-head-commit`. | `package/settings.json`, `package/codex.rules` | Not started | - | |

### Owner interaction

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-16 | Five owner decision kinds | The owner is called only for: what to build, user experience, external promises, irreversible risk, changes to the line itself. Facts are never asked. | `docs/design.md` §1.3, `docs/vision.md` | Not started | - | |
| AN-17 | Structured questions | Questions have a kind, options with the recommended one first, and are asked one at a time. Scope questions go to the Chief of Staff, not the owner. | `schema/question.schema.json`, `package/skills/ask-one-by-one/` | Not started | - | |
| AN-18 | Owner waits do not stop the line | Work not blocked by the owner keeps flowing. `andon waiting` lists what waits on the owner and lets them answer from a pane. | `docs/adr/0042-owner-waits-do-not-stop-the-line.md`, `internal/waiting/` | Not started | - | |
| AN-19 | Lamp only when the owner is needed | A visible signal (sidebar, Stream Deck key) lights only on owner waits. | `docs/adr/0043-lamp-lights-on-owner-waits.md`, `docs/adr/0045-stream-deck-lamp.md` | Not started | - | |
| AN-20 | Record vs deliver notifications | Notifications are either logged or delivered (`andon news ack`); the inbox is narrowed to "Needs you". | `docs/adr/0010-news-ack.md`, `docs/adr/0015-inbox-needs-you.md` | Not started | - | |
| AN-21 | Owner digest | Periodic digest built from ledger, dispatcher and merged PRs; rendered as HTML and sent to Slack. | `internal/digest/`, `docs/adr/0044-owner-digest.md` | Not started | - | |

### Automation loop

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-22 | Dispatcher | Resident loop: launches reviewers, runs the gate, merges approved work, returns fixes to workers, turns needs_human into questions, wakes the Chief of Staff through hooks, restarts after provider failures. Locked against double runs. | `internal/dispatcher/`, `docs/dispatcher.md` | Not started | - | |
| AN-23 | Worker hand-back contract | Workers return through `andon issue report`, `review-request`, `ready`, `ask`. A Stop hook blocks a worker from ending without a report or question. | `internal/issue/`, `package/hooks/`, `schema/report.schema.json` | Not started | - | |
| AN-24 | Worker process | Understand, plan, work, check, complete, retro. Look for the same problem elsewhere by default. Stop only when scope blocks the work. | `package/skills/worker/SKILL.md` | Not started | - | |
| AN-25 | Estimate vs actual | Briefs carry small/medium/large estimates; workers may dispute them in the report; drift is measured and reported. | `docs/adr/0014-issue-estimate.md`, `schema/report.schema.json` | Not started | - | |
| AN-26 | Worker journal | Each worker writes a candid journal per issue (process, impressions, improvement ideas). Never graded. | `docs/adr/0024-worker-journal.md` | Not started | - | |
| AN-27 | Signals intake | Pulls GitHub CI failures, GitHub issues, Sentry, Linear and Cloudflare into the ledger; links a broken main to the breaking change. | `internal/signal/`, `docs/adr/0051-signals-flow-and-breaking-change.md` | Not started | - | |
| AN-28 | Triage | Collects unprocessed items, applies decisions with a per-run cap, and a safety net for items closed by mistake. | `internal/triage/`, `docs/adr/0030-triage-close-safety-net.md` | Not started | - | |
| AN-29 | Retrospective improvement loop | Collects runs, finds patterns, and turns them into fix issues for skills, prompts, tests and AGENTS.md. Skills never rewrite themselves. | `internal/retro/`, `docs/adr/0028-improvement-loop.md` | Not started | - | |
| AN-30 | Idle slots run upkeep | Free worker slots run triage, retro and inspection. | `docs/adr/0047-idle-slots-run-upkeep.md` | Not started | - | |
| AN-31 | Measure | Flow (wait time, throughput, WIP), efficiency (owner touches by kind, auto-merge rate, gate reject rate), counter-metrics (reverts, repeat issues, reopens), tokens per issue. | `internal/measure/`, `docs/adr/0049-owner-touches-by-kind.md` | Not started | - | |

### Rigor and knowledge

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| AN-32 | JSON Schema contracts | Every machine-read file has a schema; `andon schema check`; tests fail if code writes JSON without the schema writer. | `schema/`, `docs/contract.md`, `internal/contract/` | Not started | - | |
| AN-33 | Process definitions in YAML | Workstreams and state machines in YAML, rendered to docs with Mermaid diagrams and checked in CI. | `process/`, `internal/process/`, `docs/adr/0017-process-definitions.md` | Not started | - | |
| AN-34 | Formal model of the issue lifecycle | TLA+ model checked in CI and mapped to the process states. | `model/`, `docs/adr/0025-formal-model-in-repo.md` | Not started | - | |
| AN-35 | Cell wiki and memory distillation | LLM Wiki method for cell knowledge; agent auto memory is the intake, distilled into the wiki. | `docs/adr/0016-cell-wiki-llm-wiki.md`, `docs/adr/0020-auto-memory-as-intake.md` | Not started | - | |
| AN-36 | Rule-and-enforcer AGENTS.md | Every rule in AGENTS.md is paired with what enforces it (a test, hook or setting, or "none" with a reason); a test lints the table. | `AGENTS.md`, `tests/agents-md.sh` | Not started | - | |
| AN-37 | Public-safety check | A test scans every file for secret shapes and an out-of-repo deny list of personal values. | `tests/public.sh`, `tests/README.md` | Not started | - | |

## Ratio (RA)

### Team and planning

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| RA-01 | Generated team | From one request, proposes workers, reviewers, stakeholders and acceptance criteria. Fixed roster and solo modes also exist. | `README.md` "Teams, communication, and review" | Not started | - | |
| RA-02 | Frozen plan with write ownership | The lead reviewer freezes assignments and workspace-relative write paths (`submit_plan`). Nobody writes before that. | `crates/ratio-engine/src/orchestrator.rs` | Not started | - | |
| RA-03 | Unanimous plan acknowledgement | Every worker acks the exact plan ID (`ack_plan`) or objects (`object_to_plan`), which sends the team back to coordination. | `README.md` "How a run works" | Not started | - | |
| RA-04 | Typed task DAG | One task per worker with predecessors and acceptance criteria; validated for references and cycles; workers start when predecessors finish. | `crates/ratio-protocol/` | Not started | - | |
| RA-05 | Plan repair | Detects missing, duplicate and unknown worker IDs; falls back to one typed assignment per worker. | `README.md` "Teams, communication, and review" | Not started | - | |
| RA-06 | Planning and review panels | Up to 64 reviewers and stakeholders with personas and model overrides; the lead synthesizes their reports. | `examples/fullstack-stakeholders.toml` | Not started | - | |
| RA-07 | Typed verdict | `submit_verdict` is the lead's only call: approve, reject or needs_revision with instructions. Revise loops within a cycle budget. | `crates/ratio-engine/src/orchestrator.rs` | Not started | - | |
| RA-08 | Add worker mid-run | Read-only onboarding with an incumbent mentor and a stakeholder, disjoint write paths, then every worker re-acks the amended plan. | `crates/ratio-engine/src/orchestrator/onboarding.rs` | Not started | - | |

### Communication and coordination

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| RA-09 | Mailbox messaging | `send_message` between agents with byte budgets scaled to context; delivered at request boundaries. Optional compact BWP format. | `README.md` "Messages" | Not started | - | |
| RA-10 | Stakeholder Q&A broadcast | A stakeholder's answer to one worker is broadcast to all workers; finished workers resume on new mail. | `README.md` "Messages" | Not started | - | |
| RA-11 | Shared run memory | `remember`/`recall` with author attribution and evidence references that are checked and hashed. | `README.md` "Shared memory" | Not started | - | |
| RA-12 | Specialists and delegation | `list_specialists`, `delegate` to research, synthesis, adviser, memory and tool-operator roles in separate conversations. | `README.md` "On-demand work" | Not started | - | |
| RA-13 | Background jobs | `start_tool`, `job_status`, `await_jobs`; an agent releases its slot while jobs run. | `crates/ratio-engine/src/jobs.rs` | Not started | - | |
| RA-14 | Operator steering | Pause, resume, stop, guide (verbatim instruction to active agents), submit information (lead routes it), resume saved, fork. | `README.md` "Steering a run" | Not started | - | |

### Workspace safety

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| RA-15 | Staged publication | Workers edit private trees; ownership-checked deltas merge into a candidate; verification runs on a copy; a SHA-256 receipt and approval are needed; publish matches the digest and preserves unrelated local edits. | `README.md` "Staged publication" | Not started | - | |
| RA-16 | Verification commands | Up to 16 commands run by the engine, not the agents; failures block approval in both modes; output keeps start and end. | `README.md` "Verification commands" | Not started | - | |
| RA-17 | Tagged line edits | Path-seeded 64-bit line tags, snapshot IDs, stale-tag rejection, line hints, atomic batches, mode preserved; hex reads for binaries. | `crates/ratio-engine/src/tools.rs` | Not started | - | |
| RA-18 | Gitignore-aware search | `search_files`/`find_files` skip ignored, binary and large files; capped, paginated, 10 s timeout. | `README.md` "Workspace and publication" | Not started | - | |
| RA-19 | Bounded shell tool | Required workdir, command arrays, timeouts, descendant process cleanup, head-and-tail output. | `README.md` "Workspace and publication" | Not started | - | |
| RA-20 | Per-actor tool permissions | Inspection shell is opt-in; `forbidden_tools` per actor ID; queued forbidden calls are refused on resume. | `README.md` "Workspace and publication" | Not started | - | |

### Extensions and models

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| RA-21 | MCP with tool policy | Per-server allowlist, allow_all or deny list; separate `inspection_tools`; progressive discovery (`mcp_list`, `tool_search`, `mcp_call`); per-call or per-worker server lifetime; unknown outcomes never replayed. | `crates/ratio-engine/src/tools/mcp.rs` | Not started | - | stdio only |
| RA-22 | Skill directories | `SKILL.md` folders discovered by agents through `read_skill`. | `README.md` "Local extensions" | Not started | - | |
| RA-23 | Project instructions auto-load | Reads AGENTS.md, CLAUDE.md, CONTRIBUTING.md into every prompt within a budget, deduplicated, frozen at run start. | `README.md` "Project instructions" | Not started | - | |
| RA-24 | Provider abstraction | Any OpenAI-compatible endpoint; Chat Completions or Responses; streaming or JSON; model per role and per agent; layered reasoning effort; legacy flags; credential masking. | `crates/ratio-engine/src/api.rs` | Not started | - | |
| RA-25 | Context compaction | Token estimates, compaction to about 90% of input space, calibration from reported usage, retry with a concision instruction on output-cap hits. | `crates/ratio-engine/src/context.rs` | Not started | - | |
| RA-26 | Budgets and graceful limits | Caps on cycles, requests, tokens, runtime, plan attempts and tool rounds. At the tool-round cap, tools close and the agent must report what is done. | `README.md` "Limits" | Not started | - | |
| RA-27 | Strict config with precedence | Flags, then env, then profile, then OpenAI env fallback; unknown keys fail with the valid keys listed. | `crates/ratio-engine/src/config.rs` | Not started | - | |

### Record and observability

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| RA-28 | SQLite run journal | WAL journal of state, IPC, tool audit (full result vs model-visible result), budgets; unknown tool outcomes flagged; resume and fork. | `crates/ratio-engine/src/journal.rs` | Not started | - | |
| RA-29 | Web dashboard | Overview, timeline, agents, communication (sequence, lanes, route matrix), tools and files, triage; keyboard driven; private token URL on 127.0.0.1. | `crates/ratio/src/web.rs`, `crates/ratio/src/web/` | Not started | - | |
| RA-30 | Read-only share links | Separate public port serving one run's history; replace and revoke links. | `README.md` "Share a run through Tailscale Funnel" | Not started | - | |
| RA-31 | Terminal UI | Activity grid, communication view, workflow view, guidance and add-worker from the keyboard. | `crates/ratio/src/ui.rs` | Not started | - | |
| RA-32 | Headless, detached and control | `--headless`, `--detached`, `--attach`, `--events --follow` as JSON Lines, `--control` over a socket or named pipe. | `README.md` "Detached runs and control" | Not started | - | |
| RA-33 | Metrics, traces, evaluation | `--metrics`, `--otlp-trace`, `--evaluate` with a rules file; meaningful exit codes (0, 1, 2, 3, 4, 130). | `README.md` "Metrics and evaluation" | Not started | - | |
| RA-34 | Setup diagnostics | `--check-provider`, `--plan-only`, `--check-mcp`, and a start page that reports a broken profile before a run. | `README.md` "Check the setup" | Not started | - | |
| RA-35 | Scripted demo provider | A scripted local provider drives the dashboard and TUI for screenshots and Playwright tests. | `docs/screenshots/capture.mjs`, `crates/ratio/tests/` | Not started | - | |

## CodeKB (CK)

### Shipped

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| CK-01 | Spaces from Git or zip | Each analyzed codebase is a space; source archived; Git host allowlist; private repo tokens encrypted with KMS. | `docs/local.md`, `backend/src/gitcreds/` | Not started | - | |
| CK-02 | Multi-language parsing | Tree-sitter symbols for Python, JS, TS, Java, Kotlin, Go, Rust, C, C++, C#, PHP, Ruby, Terraform, Dart. | `backend/src/parsers/`, `docs/languages.md` | Not started | - | |
| CK-03 | Call graph | Rebuilds which function calls which across the codebase. | `backend/src/analysis/` | Not started | - | |
| CK-04 | Business-behavior index | An LLM describes each function in business language including what its callees do; descriptions are embedded and searchable. | `README.md` "How CodeKB builds an understanding", `backend/src/prompts/` | Not started | - | Core idea |
| CK-05 | Secret and PII masking | A Bedrock Guardrail masks secrets and PII before text reaches the model; IAM denies model calls without it. | `docs/local.md`, `infra/cli/setup_aws.sh` | Not started | - | |
| CK-06 | Semantic search by intent | `get_component_from_description` finds code by what it does. | `backend/src/vector/`, `docs/mcp.md` | Not started | - | |
| CK-07 | Graph navigation tools | Find, search, list and show components; `show_dependencies` with incoming dependents for impact; `trace_flow`; call graph with source. | `backend/src/mcp/tools/`, `docs/mcp.md` | Not started | - | |
| CK-08 | Space Overviews | Generated Markdown: business overview, application architecture, tech stack, deployment architecture. | `README.md` "What you get" | Not started | - | |
| CK-09 | Hyperspaces | Group related repos so search, chat and overviews span a whole system. | `README.md`, `docs/mcp.md` | Not started | - | |
| CK-10 | Agent Hopper | Repo-aware chat grounded in the analyzed code, with an Impact Analysis mode. | `backend/src/agent/` | Not started | - | |
| CK-11 | MCP server | Streamable HTTP at `/mcp/mcp`; OAuth sign-in with localhost callbacks; same space authorization as the UI. | `backend/src/mcp/`, `docs/mcp.md` | Not started | - | |
| CK-12 | Incremental refresh | Re-parses changed files, walks the call graph backwards to re-summarize affected callers, reuses the rest; the last good index stays searchable if a refresh fails. | `README.md` step 5, `backend/src/flow/` | Not started | - | |
| CK-13 | Space authorization | Per-user access to spaces and hyperspaces; Cognito sign-in in the AWS deployment. | `backend/src/authz/`, `docs/security.md` | Not started | - | |
| CK-14 | Default exclusions | Tests, build output and AI-agent folders excluded by default; configurable patterns. | `docs/faq.md` | Not started | - | |
| CK-15 | Job pool backpressure | Caps concurrent analyses per process; returns 429 with Retry-After; marks jobs failed after 12 h without progress. | `README.md` "Known limitations" | Not started | - | |
| CK-16 | Per-workload models | Separate model, thinking and effort settings per workload. | `docs/configuration.md` | Not started | - | |
| CK-17 | OpenTelemetry logs | OTLP export, optionally to CloudWatch. | `docs/configuration.md` | Not started | - | |
| CK-18 | One-command AWS deployment | CDK app for ECS Fargate, CloudFront, WAF rate limiting and Cognito. | `infra/`, `docs/deployment.md` | Not started | - | |

### Roadmap

| ID | Feature | What it does | Source | Status | Priority | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| CK-19 | Dynamic hyperspaces | Detect connected repos (service calls, shared libraries) and group them automatically. | `ROADMAP.md` Later | Not started | - | Roadmap |
| CK-20 | Non-code material | Link design docs, ADRs and API specs to the code they describe. | `ROADMAP.md` Exploring | Not started | - | Roadmap |
| CK-21 | Deeper insights | Change impact analysis, dead-code detection, mapping tests to components. | `ROADMAP.md` Exploring | Not started | - | Roadmap |
| CK-22 | Ignore file | Per-repo `.codekbignore`, editable in the UI. | `ROADMAP.md` Now | Not started | - | Roadmap |
| CK-23 | Cost and time estimates | Estimate before analyzing a repository. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-24 | Scheduled refresh | Refresh spaces automatically on a schedule. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-25 | Resumable and stoppable analysis | Resume after restarts; stop a running analysis; space-level locking. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-26 | AI gateway routing | Route model calls through a gateway such as Portkey. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-27 | Benchmarking | Measure the effect of model, prompt and parsing changes. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-28 | Audit log | Who did what, with a dashboard. | `ROADMAP.md` Next | Not started | - | Roadmap |
| CK-29 | Metrics dashboard | API and MCP latency, errors and token usage via OpenTelemetry metrics. | `ROADMAP.md` Now | Not started | - | Roadmap |
| CK-30 | Scale-out MCP | MCP and OAuth across multiple containers without session affinity. | `ROADMAP.md` Now | Not started | - | Roadmap |

## Integration notes

Gaps between the projects, found in the code. Details in `docs/research/resources-fit.md`.

| ID | Gap | Affects |
| --- | --- | --- |
| X-01 | Ratio MCP is stdio only; CodeKB MCP is Streamable HTTP. Needs a bridge such as `mcp-remote`. | RA-21, CK-11 |
| X-02 | Ratio knows nothing of Andon's hand-back contract; a wrapper must map `ra` exit codes and its assessment into `andon issue report` and open the PR. | AN-08, AN-23, RA-32, RA-33 |
| X-03 | Andon and Ratio both plan, verify and gate. Decide which owns the final merge decision. | AN-13, RA-07, RA-15 |
| X-04 | Andon needs Linux or WSL with Docker; CodeKB needs Linux or macOS, Docker and AWS Bedrock; Ratio runs anywhere with Rust 1.85+. | AN-01, CK-18 |
| X-05 | Three separate model credentials: OpenAI-compatible (Ratio), Claude Code and Codex (Andon), Bedrock (CodeKB). | RA-24, AN-08, CK-16 |
