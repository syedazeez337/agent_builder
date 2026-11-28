# ab_httpc

HTTP client for `agent_builder`, built on stock `Req` and stock `Finch` (`Mint`).

## Scope and guarantees

- **Transport:** One supervised `Finch` instance per `AB.HTTPC.Supervisor` with a single bounded HTTP/1.1 pool shard per origin (`:pool_size`, `:pool_count` fixed to `1`, `:conn_max_idle_time`, `:pool_max_idle_time`, `:send_timeout` with `send_timeout_close: true`). Buffered requests run through stock `Req` with Req's retry, redirect, decompression, and body decoding disabled so our own modules own those policies.
- **Strict TLS (`AB.HTTPC.TLS`):** Every HTTPS pool uses `:verify_peer`, RFC 6125 HTTPS hostname verification (`:public_key.pkix_verify_hostname_match_fun(:https)`), and the OS CA trust store (`:public_key.cacerts_get/0`) by default. `:verify_none`, custom `:verify_fun`, and legacy TLS versions below 1.2 are rejected.
- **Single admission owner (`AB.HTTPC.HostLimits`):** Per-host concurrency permits and ETS/`:atomics` token-bucket rate limits live in `HostLimits`. Every acquire message carries the request's absolute monotonic deadline on the configured `AB.Observe.Clock`. Expired or dead callers are dropped and never granted a permit. Permits are released automatically when the holder exits.
- **One absolute deadline:** Each request fixes one absolute monotonic deadline when the caller starts. Host admission, Finch checkout (`pool_timeout`), response reads (`receive_timeout`, `request_timeout`), stream open, and stream reads derive their waits from that deadline. The pool's `connect_timeout` bounds TCP connect and TLS handshake. Its `send_timeout` covers writes that block on socket back-pressure and closes the socket on a send timeout. The driver can accept a single write into its queue immediately even if the peer has stopped reading. In that case the response wait detects the stall. Pool sockets use `linger: {true, 0}` so TCP close discards queued output immediately and can reset the connection.
- **Remote outcome on timeout:** The pool's connect and send timeouts may exceed a short request deadline. Stock Finch can send a request after its deadline if connection setup finishes late. `{:error, %AB.HTTPC.Error{type: :timeout, reason: :timeout}}` leaves the remote outcome unknown. Callers making billable or non-idempotent requests must treat it as unknown.
- **Circuit breaker (`AB.HTTPC.CircuitBreaker`):** One `:gen_statem` per host under a `DynamicSupervisor` with `max_children`, backed by supervisor-owned ETS snapshots so open circuits survive crashes.
- **Billable POST safety (`AB.HTTPC.Retry`):** Automatic retries apply only to idempotent methods (`GET`, `HEAD`, `OPTIONS`, `PUT`, `DELETE`). Non-idempotent requests (`POST`, `PATCH`) are never retried unless the caller opts in explicitly.
- **Streaming and SSE (`AB.HTTPC.Stream`, `AB.HTTPC.SSE.Parser`):** One supervised worker under `StreamSupervisor` (`max_children`) and one supervised reader task under `StreamReaderSupervisor` (`Task.Supervisor` with `max_children`). HTTP/1.1 passive sockets provide real back-pressure: the worker withholds the reply to the Finch reader until the consumer drains the previous chunk.

## Supervision tree (`AB.HTTPC.Supervisor`, `:rest_for_one`)

1. `Registry` (`:unique`) for per-host circuit breakers.
2. `Finch` for bounded HTTP/1.1 connection pools.
3. `AB.HTTPC.HostLimits` for per-host concurrency permits and idle bucket sweeps.
4. `BreakerSupervisor` (`DynamicSupervisor`, bounded by `:max_breakers`).
5. `StreamSupervisor` (`DynamicSupervisor`, bounded by `:max_streams`).
6. `StreamReaderSupervisor` (`Task.Supervisor`, bounded by `:max_streams`).

## Telemetry and secret redaction (documented limit)

Finch and Mint emit their own telemetry events (`[:finch, ...]`, `[:mint, ...]`) whose metadata can contain raw request structs and raw request headers (including `Authorization`, API keys, and cookies).

**Rule:** No telemetry handler in this repository may log, print, or persist Finch or Mint telemetry metadata.

Our own `[:ab, :httpc, ...]` events (listed in `AB.HTTPC.Telemetry.events/0`) are redacted and never include request headers, query strings, or request bodies.

## TLS key logging (`SSLKEYLOGFILE`, documented limit)

All pools use the strict default pool configuration with `ssl_key_log_file: ""` in `conn_opts`, which disables `Finch.SSL.maybe_log_secrets/3` so TLS session secrets are never written to disk even if `SSLKEYLOGFILE` is set in the environment. Note an upstream Finch 0.25.0 limit: `Finch.pool_options!/1` evaluates its empty default pool before applying `:pools`, which calls `File.open!/2` on `SSLKEYLOGFILE` at startup. A writable path creates an empty 0-byte file without writing any keys, and an inherited `SSLKEYLOGFILE` pointing to an unwritable path or a directory makes Finch fail at startup. Do not set `SSLKEYLOGFILE` in production environments.
