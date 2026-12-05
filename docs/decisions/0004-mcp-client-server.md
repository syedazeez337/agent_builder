# 0004. MCP client and server: native `ab_mcp` on umbrella primitives instead of `ex_mcp`

- **Status:** accepted, 2026-12-05
- **Rungs:** 17 (MCP)

## Context

Rung 17 requires an MCP client over stdio and Streamable HTTP, a stdio server, and a loopback HTTP server with per-session access tokens (or OAuth 2.1 when exposed), pinned to protocol revision `2026-07-28`. The plan asks us to evaluate `ex_mcp` first.

We inspected `ex_mcp 1.8.1` on Hex (`2026-10-31`). Its dependency tree requires:

- `plug_cowboy ~> 2.7` and `cowlib ~> 2.20` (a second HTTP server stack alongside Bandit from rung 14)
- `mint ~> 1.10`, `mint_web_socket ~> 1.0`, and `castore ~> 1.0` (a second HTTP client and CA bundle alongside `AB.HTTPC` and OTP's OS trust store from rung 6)
- `ex_json_schema ~> 0.10` (a second JSON Schema engine alongside Draft 2020-12 `AB.Data.Schema` from rung 2)
- `jason ~> 1.4` (a second JSON encoder alongside Elixir's stdlib `JSON`)

`ex_mcp` also does not route stdio child processes through `AB.Process` (rung 3 supervised process-group cleanup across Windows, macOS, and Linux) or route loopback HTTP security through `AB.HTTP` (rung 14 Host-header DNS-rebinding refusal and constant-time SHA-256 session tokens).

## Decision

Implement `apps/ab_mcp` directly in pure Elixir with zero additional external dependencies, reusing the umbrella primitives built in earlier rungs:

1. **JSON and Draft 2020-12 validation:** `AB.Data.JSON` and `AB.Data.Schema` (rung 2).
2. **Stdio client transport:** `AB.Platform.Executable` and `AB.Process` (rung 3).
3. **Streamable HTTP client transport:** `AB.HTTPC` and `AB.HTTPC.SSE.Parser` (rung 6).
4. **Loopback Streamable HTTP server:** `AB.HTTP.start_server/1` (rung 14), supporting per-session access tokens by default and a `:verify` callback for OAuth 2.1 tokens when exposed.
5. **Tool redaction and exposure:** `AB.Tools.Redact` and `AB.Tools` (rung 7).

Protocol revision `2026-07-28` is pinned as the default requested and advertised revision, with standard MCP version negotiation on the server so clients on older revisions (such as `2025-11-25`, `2025-06-18`, `2025-03-26`, or `2024-11-05`) interoperate without hacks.

## Consequences

- Zero new Hex dependencies and zero duplicate HTTP, JSON, CA, or schema stacks.
- Every MCP stdio child inherits cross-platform process-group cleanup and bounded line framing from `AB.Process`.
- Every MCP HTTP server inherits loopback binding, Host-header verification, header/body bounds, and constant-time token checks from `AB.HTTP`.
- We maintain the JSON-RPC 2.0 and MCP method framing in `apps/ab_mcp` directly, which is small and well-specified.
