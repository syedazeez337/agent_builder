# Formal verification with Lean 4 (Lynx)

This repository uses [Lynx](https://github.com/josevalim/lynx) (`{:lynx, "~> 0.2", only: :lean}`) to prove invariants about real compiled Elixir modules with Lean 4's kernel.

## Scope: what gets Lean proofs and what does not

Lean verification is selective and permanent. It covers the small, high-stakes cores where an edge-case bug has high blast radius:

- **Security and merge gates:** `AB.Factory.Gate`, `AB.Tools.Policy`, `AB.Platform.Path`.
- **Pure state-machine and budget cores:** `AB.Journal` effect projection, `AB.Agent.Engine` budget/terminal-state reducers, and future M3 team transition cores.
- **Small BEAM concurrency protocols:** mailbox cleanliness in `AB.Platform.start_registry/2` and `AB.Agent.Gateway.wait_ms/1`.
- **Hostile-input parsers:** `AB.HTTPC.SSE.Parser`.

Do **not** write Lean proofs for I/O glue, CLI tasks, LiveView UI, or OS-level adapters (`:file`, `:disk_log`, `Port`, HTTP sockets, `process.ps1`, Windows symlinks/SMB). Those are verified by ExUnit, StreamData property tests, hard-kill chaos suites, and real-repo evals.

## Local setup

Standard development (`mix compile`, `mix test`, `mix check`) does **not** require `elan` or Lean 4. `:lynx` is scoped to `only: :lean`.

To run Lean proofs locally:

1. Install [Elan](https://github.com/leanprover/elan) so `elan`, `lean`, and `lake` are in `PATH`.
2. Install the pinned toolchain from [lean-toolchain](../../lean-toolchain):
   ```bash
   elan toolchain install "$(cat lean-toolchain)"
   ```
3. Run the verification suite from the umbrella root:
   ```bash
   mix test.lean
   ```
   (On Windows PowerShell or Unix, `mix test.lean` automatically selects `MIX_ENV=lean` via `cli/0` `preferred_envs` and sets `MIX_ENV=lean` for `Mix.Tasks.Test`.)

## Adding Lean laws to another umbrella app

1. Add `{:lynx, "~> 0.2", only: :lean}` and `test_paths: if(Mix.env() == :lean, do: ["laws"], else: ["test"])` to `apps/<app>/mix.exs`.
2. Add `laws` to `apps/<app>/.formatter.exs` inputs (`"{lib,test,laws,priv}/**/*.{ex,exs}"`).
3. Create `apps/<app>/laws/test_helper.exs` (`ExUnit.start()`) and `apps/<app>/laws/*_laws_test.exs`.
4. Add `--app <app>` to `run_lean_tests/1` in root `mix.exs`.
5. Run `mix ab.audit_native`, `mix format --check-formatted`, `mix check` (in `:test`), and `mix test.lean` (in `:lean`).

## Rules for Lean laws and proofs

- **No cheating:** `sorry`, `admit`, `native_decide`, and custom axioms are forbidden (Lynx's kernel check enforces this).
- **Keep pure cores pure:** Avoid `:re` (regex), `Enumerable` protocol dispatch, and unnecessary `KeyError` dot-access inside verified pure cores so Lynx translates the real module cleanly without cutoffs.
- **Keep `lean-toolchain` synced:** When upgrading `:lynx`, update the root `lean-toolchain` file to match `deps/lynx/lean-toolchain`.
- **CI:** Every PR runs `lean-verify (ubuntu-latest)` alongside the 3-OS `check` matrix. Both must pass before merge.
