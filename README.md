# agent_builder

An agent system built from the ground up in Erlang/Elixir, running natively on Windows, macOS and Linux.

It brings together three ideas, studied from open-source projects and rebuilt on the BEAM:

- **A software factory** (inspired by [andon](https://github.com/mitaku/andon)): issues flow from a ledger to merged pull requests, a rule-based gate decides what merges, and the owner is called only for real decisions.
- **Agent teams** (inspired by [ratio](https://github.com/19h/ratio)): a frozen plan with write ownership, a task graph, verification before publication, and a typed verdict.
- **Code understanding** (inspired by [codekb](https://github.com/awslabs/codekb)): a native code explorer with a components viewer and built-in visualizations, also served to agents over MCP.

The upstream projects are reference material only. Nothing of theirs is installed or run.

## Status

Building. Progress is tracked in the [milestones](https://github.com/syedazeez337/agent_builder/milestones); every agent follows [AGENTS.md](AGENTS.md).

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
