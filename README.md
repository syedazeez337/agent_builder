# agent_builder

An agent system built from the ground up in Erlang/Elixir, running natively on Windows, macOS and Linux.

It brings together three ideas, studied from open-source projects and rebuilt on the BEAM:

- **A software factory** (inspired by [andon](https://github.com/mitaku/andon)): issues flow from a ledger to merged pull requests, a rule-based gate decides what merges, and the owner is called only for real decisions.
- **Agent teams** (inspired by [ratio](https://github.com/19h/ratio)): a frozen plan with write ownership, a task graph, verification before publication, and a typed verdict.
- **Code understanding** (inspired by [codekb](https://github.com/awslabs/codekb)): a native code explorer with a components viewer and built-in visualizations, also served to agents over MCP.

The upstream projects are reference material only. Nothing of theirs is installed or run.

## Status

Building. Milestone 1 (`One issue end to end`, rungs 0 to 13), Milestone 2 (`Watch and connect`, rungs 11 and 14 to 17), Milestone 3 (`Teams`, rung 18), and Milestone 4 (`Native code explorer`, rungs 19 to 27 plus MCP explorer tools) are implemented. Progress is tracked in the [milestones](https://github.com/syedazeez337/agent_builder/milestones); every agent follows [AGENTS.md](AGENTS.md).

## Timeline

The order in which features and functionality arrive, and where each one stands. The integrator updates this list whenever a rung merges or starts. Status: **Done**, **In progress**, **Next** or **Planned**.

The application becomes usable at step 7 (one agent from the command line) and does its main job at step 10 (milestone 1).

| Step | Functionality | Rungs | Status |
| --- | --- | --- | --- |
| 1 | **Foundations.** Cross-OS paths, files and executables; data contracts with JSON Schema validation; a content-addressed blob store; telemetry, structured logs and an all-weather test kit (fault injection, chaos, test clock). | 0, 1, 3, 5 | Done |
| 2 | **Explorer groundwork.** Graph layout engine and the explorer benchmark with fixtures. | 19, 22 | Done |
| 3 | **Run programs safely.** Start, stream and stop child processes with whole-tree cleanup on all three OSes, even after a crash. | 2 | Done |
| 4 | **Durable journal.** Every run and effect recorded; recovery after a crash without replaying an effect blindly; unclear effects held for the owner. | 4 | Done |
| 5 | **Talk to models.** HTTPS client with verified TLS, streaming and per-host limits; provider adapters (Anthropic, then OpenAI-compatible) with token and cost accounting, plus a scripted mock provider. | 6, 7 | Done (live smoke by the owner: numes.ai passes; issue #8 open until recorded) |
| 6 | **Safe tools and workspaces.** Tool registry with permissions and secret redaction; one private git worktree per issue, with verification bound to the exact commit. | 8, 9 | Done |
| 7 | **First usable: run one agent.** From the command line, an agent works on a small task in a local worktree. Checked by two tests: a tool round-trip against the live model API (rung 7), and finishing a task after being killed mid-run with the scripted provider (rung 10). After a crash, a model request whose outcome cannot be confirmed is held for the owner, never sent again blindly. | 7, 10 | Done (CLI `mix ab.agent`) |
| 8 | **Other agents as workers.** Claude Code, Codex and agy as optional worker plugins with typed results. | 11 | Done |
| 9 | **GitHub.** Pull requests, checks and comments; merge only at the reviewed head commit. | 12 | Done |
| 10 | **Milestone 1: one issue, end to end.** An issue in the ledger becomes a reviewed, merged pull request; the gate decides, and policy approval is needed only for tier C changes. An effect whose outcome cannot be established after a crash (for example an interrupted merge) is held for the owner. Command line only. | 13 | Done (PR #81 merged) |
| 11 | **Milestone 2: watch and connect.** A local browser console to watch and control runs; agents connect over MCP. | 14 to 17 | Done (PR #119 merged) |
| 12 | **Milestone 3: teams.** Agent teams (`ab_team`) with a frozen plan, disjoint write ownership, a task DAG, bounded objection handling, and a typed verdict used as gate evidence. | 18 | Done |
| 13 | **Milestone 4: code explorer.** Code index (`ab_index`), syntax highlighting (`ab_source`), browser and components viewer (`/explorer`), visualizations (`/explorer/visualizations`), dataflow summaries and embeddings (`ab_summary`), language-server plugins (`ab_lsp`), desktop window (`ab_desktop`), and MCP explorer tools (`AB.Index.MCP`). | 19 to 27 | Done (PR #129 merged; UI revamp tracked in #130) |
| 14 | **Milestone 6: packaging.** Installable releases that run in the background. | 28 | Planned |
| 15 | **Milestone 5: grow the factory.** Measurement, retrospectives, triage, routines and similar features, each when a real need appears. | | On demand |
| 16 | **[Hardening, speed and simplification](https://github.com/syedazeez337/agent_builder/milestone/7).** Performance hot paths (`#68` to `#80`), formal invariants and property tests (`#85`), explicit state machines (`#83`), codebase simplification (`#84`), Explorer UI revamp (`#130`), and agentic engineering upgrades (`#121`, `#122`, `#128`). Runs alongside milestones 1 to 6. | | In progress (PR #87, #111 merged) |
## Rules

- Pure Erlang/Elixir: the official OTP distribution and pure Erlang/Elixir Hex packages. No Rust, no C NIFs, no Go or Rust tool binaries.
- Agent harnesses (Claude Code, Codex, agy) are optional plugins; the core works without them.
- Native on Windows: no WSL, no Docker.

## Documents

| Document | What it holds |
| --- | --- |
| [docs/plan/ladder.md](docs/plan/ladder.md) | The plan of record: 29 rungs in 6 milestones, each with its dependencies and done criteria |
| [docs/plan/parallel.md](docs/plan/parallel.md) | Parallel waves, lanes and the rules for working in parallel |
| [docs/features/tracker.md](docs/features/tracker.md) | Catalog of 102 features from the three reference projects |
| [docs/research/](docs/research/) | Research notes |
| [docs/reviews/](docs/reviews/) | Independent reviews of the plan by Codex and agy, with a synthesis |

## Setup

Windows (PowerShell 7):

```powershell
./scripts/setup-beam.ps1
```

macOS and Ubuntu:

```sh
sh ./scripts/setup-beam.sh
export PATH="$HOME/.elixir-install/installs/otp/29.1.2/bin:$HOME/.elixir-install/installs/elixir/1.20.5-otp-29/bin:$PATH"
```

Both scripts install the pinned Erlang/OTP 29.1.2 and Elixir 1.20.5 for the current user, with no admin rights. On Windows the script also updates your user PATH; open a new terminal afterwards. On macOS and Ubuntu, add the `export` line to your shell profile.

Other Linux distributions: the upstream installer supports Ubuntu only. Install Erlang/OTP 29.1.2 and Elixir 1.20.5 (built for OTP 29) another way, put them on PATH, and continue below.

Then:

```sh
mix deps.get
mix check   # format, compile with warnings as errors, native-code audit, tests
```

To fetch the reference projects into `resources/` at their pinned commits:

```powershell
./scripts/resources.ps1
```
