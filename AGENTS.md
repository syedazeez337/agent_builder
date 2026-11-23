# AGENTS.md

Rules for every agent working in this repository (Claude, Codex, Gemini, or any other). These rules are not optional. When a rule conflicts with your own defaults, this file wins.

## Before you start

1. Read `docs/plan/ladder.md` (the plan of record) and the GitHub issue for your rung. Rung N is issue #N+1.
2. Read `docs/plan/parallel.md` and the decisions in `docs/decisions/`.
3. Work only on your rung, in your own worktree and branch (`rung/NN-short-name`). Do not edit files owned by another rung; if you need a change there, write it in your report.

## Hard constraints

- **Pure Erlang/Elixir.** Only the official OTP distribution and pure Erlang/Elixir Hex packages. Never add a dependency that ships C/Rust NIFs, `elixir_make`, `rustler`, a `Makefile` build, or Go/Rust/C binaries. `mix ab.audit_native` must pass.
- **Cross-platform.** Windows, macOS and Linux. Native Windows, never WSL or Docker. No symlinks. No shell strings: spawn programs with argument lists. No `/bin/sh` assumptions in Elixir code.
- **Toolchain:** Erlang/OTP 29.1.2, Elixir 1.20.5. Use Elixir's `JSON` module, not Jason.
- **No new dependency** without stating why in the PR and confirming it passes the audit.
- **Shared dependencies are declared identically in every app** of the umbrella, or Mix reports them as diverged. Current specs: `{:telemetry, "~> 1.3", manager: :mix, override: true}` (the override is required because Bandit's `thousand_island` declares telemetry with the default manager), `{:stream_data, "~> 1.2", only: :test}`, `{:jsv, "~> 0.28"}`. Reuse the spec already in another app's `mix.exs`; depend on sibling apps with `{:ab_<area>, in_umbrella: true}`.
- **Reuse merged rungs instead of re-implementing them**: file publication and retries come from `AB.Platform.Files`, paths from `AB.Platform.Path`, executables from `AB.Platform.Executable`.

## BEAM-native and all-weather (mandatory)

Read `docs/principles/beam-robustness.md` before designing anything. It is binding. In short:

- Supervise every long-lived process (no bare `spawn`); name dynamic processes with `Registry`; label them with `Process.set_label/1`.
- Crash boundaries where a failure loses least (one process per agent, run, tool call, connection, stream). Important state is rebuilt from durable storage on restart.
- Lifecycles with phases are `:gen_statem` or explicit exhaustive state records.
- Explicit timeouts on every call, receive, port read and request. No unbounded queues. No atoms from external input. Bound process memory (`max_heap_size`) where it can grow.
- Slow or external work never blocks a `GenServer` callback; run it in a supervised task.
- `:telemetry` events and `Logger` metadata at module boundaries.
- Name the weather conditions (W1 to W11 in the principles document) your code is exposed to, and test them: crashes, restarts, timeouts, bad input, disk and network failure, Windows file locks, overload.

## Layout and naming

- Umbrella project. Each rung owns one app under `apps/`, named `ab_<area>` (for example `apps/ab_platform`). Modules are namespaced `AB.<Area>` (for example `AB.Platform.Path`).
- Public interfaces are behaviours or modules with `@spec` on every public function and `@moduledoc`/`@doc` on every public module and function.
- Ship the interface first when other rungs depend on you: a small PR with behaviours, typespecs and schemas, then the implementation.

## Quality bar

- `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix test`, and `mix ab.audit_native` all pass locally before you report.
- Tests cover failure cases, not only the happy path: malformed input, timeouts, crashes, and OS differences (paths, line endings, case sensitivity, executables). Use `start_supervised!/1`; never `Process.sleep/1` to wait for something.
- Property tests (StreamData) for parsers, validators, path handling and state machines. Fault-injection or chaos tests for anything with a supervision tree.
- No dead code, no commented-out code, no TODOs without an issue number.
- Errors are tagged tuples (`{:ok, v}` / `{:error, reason}`) at module boundaries; raise only for programmer errors.
- Never log or store secrets. Never print tokens.

## Writing style for prose (docs, comments, PR text)

- Plain, direct English. Short sentences.
- No em dashes and no emojis in prose.
- Comments explain why, not what.

## Git

- Conventional, descriptive commit messages in the imperative mood. Never add a `Co-Authored-By` trailer.
- Never push, merge, rebase shared branches, or change git config. The integrator pushes and merges.

## Report when you finish

End your final message with:

```
## Report
- Rung: N, branch: rung/NN-name
- Done: what is implemented
- Checks: the exact commands you ran and their results
- Not done / risks: anything left, and why
- Interface changes: anything other rungs must know
- BEAM and weather: supervision and crash boundaries chosen, timeouts, bounds, telemetry, and which W1-W11 conditions are covered by which tests
```
