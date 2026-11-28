# agent_builder

An agent system built from the ground up in Erlang/Elixir, running natively on Windows, macOS and Linux.

It brings together three ideas, studied from open-source projects and rebuilt on the BEAM:

- **A software factory** (inspired by [andon](https://github.com/mitaku/andon)): issues flow from a ledger to merged pull requests, a rule-based gate decides what merges, and the owner is called only for real decisions.
- **Agent teams** (inspired by [ratio](https://github.com/19h/ratio)): a frozen plan with write ownership, a task graph, verification before publication, and a typed verdict.
- **Code understanding** (inspired by [codekb](https://github.com/awslabs/codekb)): a native code explorer with a components viewer and built-in visualizations, also served to agents over MCP.

The upstream projects are reference material only. Nothing of theirs is installed or run.

## Status

Building. Not usable yet as an application: what exists today are libraries (platform, data, journal contract, observability, graph layout, benchmark) with their tests. Progress is tracked in the [milestones](https://github.com/syedazeez337/agent_builder/milestones); every agent follows [AGENTS.md](AGENTS.md).

## Timeline

Last updated: 2026-11-28. The integrator updates this table whenever a rung merges or an estimate moves.

Dates are estimates, not promises. They assume two build lanes (Neon and Codex) working every day, at most two review rounds per change, about one medium rung per lane per day, and two to three days for the large rungs (6, 10, 13). The main risks are builder quota running out (it has happened twice) and a large rung needing a redesign.

### When you can use it

| Date (estimate) | What you can do | Needs |
| --- | --- | --- |
| **2026-12-08** | **First functional use:** from the command line, run one agent on a small task in a local git worktree, against the live model API; it survives being killed mid-run. | Rungs 2, 4, 6, 7, 8, 10 |
| **2026-12-12** | **Milestone 1:** put an issue in the ledger and get a reviewed, merged pull request, with the gate deciding and the owner asked only for tier C changes. Command line only. | Rungs 9, 11, 12, 13 |
| 2026-12-23 | **Milestone 2:** watch runs in a local browser console; connect agents over MCP. | Rungs 14 to 17 |
| 2026-12-30 | **Milestone 3:** agent teams with a frozen plan, a task graph and a typed verdict. | Rung 18 |
| 2027-01-09 | **Milestone 4:** the native code explorer in the browser or a desktop window, also served to agents over MCP. | Rungs 20, 21, 23 to 27 |
| 2027-01-13 | **Milestone 6:** installable releases that run in the background. | Rung 28 |
| On demand | **Milestone 5:** factory growth features, each when a real need appears. | |

The realistic range for milestone 1 is 2026-12-12 to 2026-12-19. Taking rung 11 (external harness plugins) out of milestone 1, as both reviewers proposed, would bring it about two days closer.

### Rung schedule for milestone 1

| Rung | Lane | Planned | Status |
| --- | --- | --- | --- |
| 0 Skeleton, 1 Platform, 3 Data, 5 Observability | | | Merged |
| 2 Process runner | Neon | 2026-11-29 | Final fixes |
| 4 Journal | Codex | interface merged; implementation 2026-11-29 to 12-01 | Interface merged |
| 6 HTTP client | Neon | 2026-11-30 to 12-02 | Being narrowed |
| 7 Model provider | Codex | 2026-12-02 to 12-03 | Not started |
| 8 Tools and security | Neon | 2026-12-02 to 12-04 | Not started |
| 9 Workspace | Codex | 2026-12-03 to 12-04 | Not started |
| 12 Forge adapter | Codex | 2026-12-04 to 12-05 | Not started |
| 10 Native agent engine | Neon, Codex reviews | 2026-12-05 to 12-08 | Not started |
| 11 Harness plugins | Codex | 2026-12-08 to 12-09 | Not started |
| 13 Minimal factory | Both | 2026-12-09 to 12-12 | Not started |

Explorer and UI work (milestones 2 and 4) is frozen until milestone 1 lands; rung 14 is parked on its branch.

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
