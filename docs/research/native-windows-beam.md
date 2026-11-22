# Native Windows BEAM: setup and build constraints

Research notes, 2026-11-22. Rule: everything runs natively on Windows; WSL is never used.

> **Superseded in part (2026-11-22):** Rust is no longer allowed. The Job Object helper is replaced by a pure guardian process (see `docs/plan/ladder.md`, rung 2), and Rust NIFs are out.

## Machine inventory

| Item | State |
| --- | --- |
| OS | Windows 11 Home Single Language, x64 |
| Erlang/OTP, Elixir | Not installed |
| Rust | 1.96.1 via rustup (MSVC toolchain) |
| C/C++ | Visual Studio Community 2026 with VC x64 tools |
| Node | 24.14 (nvm4w) |
| Also present | Git, gh, Go, Python, PowerShell 7.6, claude, codex, agy |
| Docker | Not installed. On Windows Home, Docker Desktop requires the WSL 2 backend, so it is out |
| Long paths | Enabled |
| Developer Mode | Enabled (symlinks without admin) |

## Target versions

- Erlang/OTP 29.1.2 (latest; OTP 28 line is at 28.5.0.8).
- Elixir 1.20.5 built for OTP 29 (`elixir-otp-29`). Elixir 1.20 supports OTP 27 to 29.

## Install options, ranked for this project

1. **Pinned per-user install with the official `install.bat`, wrapped in a repo script.** Versions live in the repo, no admin, side-by-side versions, reproducible. `install.bat` does not persist PATH, so the wrapper sets the user PATH itself.
2. **winget** (`Erlang.ErlangOTP`, `Elixir.Elixir`). Simplest, system-wide, but versions drift with `winget upgrade` and are not tied to the repo.
3. **Chocolatey** (`elixir-otp-29` lags a patch behind).
4. **mise with vfox-erlang / vfox-elixir.** Windows-capable but adds a tool and plugin layer; mise's core Erlang plugin builds from source through kerl and is not a Windows path.

## Windows constraints that shape the design

| Area | Finding | Design consequence |
| --- | --- | --- |
| `iex` in PowerShell | `iex` is an alias of `Invoke-Expression` | Use `iex.bat`, or remove the alias in `$PROFILE` |
| Child processes | `System.cmd`/Ports leave orphans when the BEAM dies; MuonTrap and erlexec are Unix-only (cgroups, signals) | Spawn agent CLIs through a small Rust helper that puts children in a Windows Job Object with kill-on-close, so the whole tree dies with the BEAM |
| PTY | No Elixir/Erlang ConPTY library exists; `open_port` cannot attach a pseudo console | Avoid PTYs: drive agents headless. `claude -p --output-format stream-json --input-format stream-json` and `codex exec --json --output-schema` both emit JSONL over plain pipes |
| NIFs | elixir_make defaults to `nmake`; Rustler and rustler_precompiled support `x86_64-pc-windows-msvc`; artifact is `nif.dll` | Prefer Rust NIFs (toolchain already installed); compile C NIFs from an environment loaded with `vcvars64.bat` |
| File watching | `file_system` ships `priv/inotifywait.exe` for Windows; `:fs_poll` is the fallback | Fine for dev reload; do not depend on it for core logic |
| Releases | `mix release` produces `.bat` scripts; `bin/<app> install` registers a Windows service managed by `erlsrv`; needs the VC++ runtime | Ship as a release plus Windows service; Burrito or Relexe if a single `.exe` is wanted |
| Shell | `/bin/sh` scripts from upstreams do not run | PowerShell 7 scripts only; Bash tool on this machine is broken anyway |

## Effect on the resources

| Project | Runs natively? | Plan |
| --- | --- | --- |
| ratio | Yes. Rust 1.85+, uses `cmd.exe` for shell and named pipes for control on Windows | Can be built and run as-is, or used as a design reference |
| andon | No. Needs Linux/WSL, Docker, bash, herdr/hc terminals | Reuse ideas only; reimplement ledger, dispatcher, gate and roles in Elixir (OTP supervisors replace terminals and the dispatcher loop) |
| codekb | No. Local mode needs Linux/macOS and Docker; needs AWS Bedrock | Reuse ideas only; parsing via a tree-sitter Rust NIF, storage local (for example SQLite) |
