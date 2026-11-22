# Review synthesis, 2026-11-22

Two independent reviews of `docs/plan/ladder.md`, both with live web search, read-only:

- Codex `gpt-6.2-astra` (reasoning high): `2026-11-22-codex-gpt-6.2-astra.md`
- agy `gemini-4-hydrogen-xhigh` (plan mode): `2026-11-22-agy-gemini-4-hydrogen.md`. 59 web searches, 32 file reads; it reported `list_dir`, `grep_search` and `read_url_content` unavailable.

## Both agree

1. **Direction is right; the ladder is not executable as written.** First milestone should be a vertical slice: one issue, one worker, one git worktree, verification, a durable report, and a gate bound to the reviewed head, on all three OSes.
2. **Dependency inversion:** rung 9 (MCP) uses rung 10's HTTP server. Split the HTTP server below MCP; split MCP into client, stdio server and HTTP server.
3. **Team runtime must run headless.** Rung 12 should not depend on the console.
4. **The guardian is not a general guarantee.** Unix needs process groups, not PPID walks. A boot reaper that kills by stored PID risks killing an unrelated process after PID reuse. Test guardian loss, early parent exit and delayed registration on all OSes.
5. **Storage plan needs rework.** `disk_log` is durable only after `sync/1`; Mnesia `disc_copies` holds everything in RAM; one authoritative log, with projections updated together with their last-applied sequence.
6. **Do not hand-write non-BEAM parsers.** Start with Erlang and Elixir; use `yecc`, installed language servers or external tools later; record unresolved call edges.
7. **Embeddings gap.** Anthropic has no embeddings API; rung 6 defines none, but rung 13 depends on them.
8. **CLI agents are a different contract.** `claude -p` and `codex exec` run their own tool loops; treat them as worker engines, not model API adapters. Claude stream-json output needs `--verbose`.
9. **Missing security layer:** execution trust boundary, credentials kept away from workers, merge credential only with the dispatcher, approval bound to the exact head SHA, secret redaction.
10. **Overbuilding:** the 102-feature tracker is a catalog, not a v1 scope. Defer panels, mid-run onboarding, share links, hyperspaces and clustering.
11. **Open question 1:** allow pure-BEAM Hex packages, forbid native code, audit the transitive dependency graph. Phoenix only without esbuild, Tailwind and `file_system`.
12. **Open question 2:** Elixir and Erlang first; next language only from real demand.

## They disagree

| Topic | Codex | agy |
| --- | --- | --- |
| `httpc` for providers | Fine for a first HTTP/1.1 adapter, with hard failure tests | Wrong; use Mint/Finch/Req |
| TLS hostname check | `httpc` HTTPS helper handles hostname matching | Wildcard certs fail without `customize_hostname_check` |
| Console | Plug + Bandit + static assets first | Bandit + LiveView with prebuilt JS |
| Storage replacement | One authoritative log, measured | `disk_log` WAL + ETS + CubDB + content-addressed files |

## Corrections to the planner's claims

| Claim | Correction | Source quality |
| --- | --- | --- |
| BEAM cannot make symlinks on Windows | Not blanket: OTP 29.1.2 omits `SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE`, so Developer Mode alone fails; an account with the privilege succeeds | Codex read the pinned OTP source |
| Atomic writes by rename | Not atomic on Windows: OTP moves the existing file aside, then moves the new one in | Codex read the pinned OTP source |
| Use OTP `:json` | Elixir 1.20 has a built-in `JSON` module that decodes `null` to `nil` | Codex |
| `httpc` TLS options | Use hostname verification explicitly (`httpc:ssl_verify_host_options/1` or `pkix_verify_hostname_match_fun(:https)`) | Both |

## Constraint conflicts raised

- OTP `crypto` itself is a NIF over OpenSSL (Codex). Define "no native code" as "nothing beyond the official OTP distribution".
- Codex CLI is written in Rust (Codex). Keep it an optional external tool; the core must work through a direct API.
- The guardian (PowerShell, `sh`) and browser JavaScript are non-BEAM code (Codex). Document them as accepted exceptions.
- No container or Job Object means no hard isolation between agents and the host (both).
- `.bat` launchers do not get native argument semantics on Windows (Codex): prefer `.exe`, pass prompts on stdin.

## Unique points worth keeping

- **Codex:** durable intent before every external effect and reconciliation after a crash; publish immutable candidates through conditional Git ref updates; retrieval benchmark before embeddings; a release smoke test at rung 0.
- **agy:** a GitHub/forge adapter rung (PRs, checks, head-SHA merges, rate limits); prompt-injection delimiters for untrusted tool output; Host-header and token checks against DNS rebinding, and MCP OAuth 2.1 for HTTP MCP; `erlsrv` services run in Session 0 as SYSTEM and lose user PATH and logins; Andon's own ADR-0050 rejected remote agent placement; a scripted mock provider and `:telemetry` for deterministic CI; a project instruction and skill loader.
