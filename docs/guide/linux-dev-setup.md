# Linux Development Setup

Quick guide to resume `agent_builder` development on a Linux machine (Ubuntu 24.04 recommended).

## 1. Clone and check out branches

```bash
git clone https://github.com/syedazeez337/agent_builder.git
cd agent_builder
```

Active branches pushed to `origin`:
- `main`: Milestone 1 complete, Lean 4 / Lynx verification (`#103`), P0/P1 hardening (`#111`), and benchmark reports (`docs/benchmarks/`).
- `feat/outperform-freehand-112`: `#113` and `#114` native/freehand harness improvements used in the Spark-X2.6-4B and Inkling-2-Mini Terminal-Bench 2.0 evaluations.
- `rung/14-http`: Parked Milestone 2 Bandit/Plug HTTP server WIP.
- `feat/warm-helper`: Windows-only warm launcher WIP (`#53`, ADR 0003).

To continue harness work on `#114` (e.g. bounded retries for `:incomplete_turn` and `:provider_unavailable`):

```bash
git checkout feat/outperform-freehand-112
```

## 2. Install Erlang/OTP 29.1.2 and Elixir 1.20.5

```bash
./scripts/setup-beam.sh
export PATH="$HOME/.elixir-install/installs/otp/29.1.2/bin:$HOME/.elixir-install/installs/elixir/1.20.5-otp-29/bin:$PATH"
```

Add that `export PATH=...` line to `~/.bashrc` or `~/.zshrc`. Note: the prebuilt `elixir-lang.org` OTP tarball targets Ubuntu (24.04 works natively; Debian may need Ubuntu container or source build).

Ensure UTF-8 locale is set:

```bash
export LANG=C.UTF-8 LC_ALL=C.UTF-8
```

## 3. Fetch dependencies and verify the build

```bash
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix ab.audit_native
mix test
```

## 4. Optional: Lean 4 formal verification (`mix test.lean`)

Install `elan` (which picks up `lean-toolchain` `v4.36.0` automatically):

```bash
curl -sSf https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh | sh -s -- -y
export PATH="$HOME/.elan/bin:$PATH"
MIX_ENV=lean mix deps.get
mix test.lean
```

See `docs/guide/lean-verification.md` for details.

## 5. Optional: Benchmarks (Modal + Harbor + Docker)

1. Install `uv` and Docker (add your user to the `docker` group).
2. Authenticate Modal:
   ```bash
   uvx modal setup
   ```
3. Deploy Inkling-2-Mini on Modal B200 (uses cached `vllm/vllm-openai:inkling-2-mini` image and existing Modal volumes):
   ```bash
   MODAL_IMAGE_BUILDER_VERSION=2025.06 uvx modal deploy scripts/benchmarks/modal_inkling2_b200.py
   python3 scripts/benchmarks/verify_inkling.py
   ```
4. Always stop Modal when done to avoid idle spend:
   ```bash
   uvx modal app stop -y inkling-2-mini-b200
   ```

## 6. Environment secrets (never commit)

Export provider keys in your local shell or secret manager as needed:
- `OPENROUTER_API_KEY`
- `NUMES_API_KEY`
- `CROWLLM_API_KEY`
