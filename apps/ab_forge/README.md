# ab_forge

Forge adapter for `agent_builder`, implementing the `AB.Forge` behaviour and
the GitHub REST adapter (`AB.Forge.GitHub`) over `ab_httpc`.

## Scope and guarantees

- **Pure REST over `ab_httpc`:** Talks to the GitHub REST API directly over
  `AB.HTTPC` without spawning `gh` subprocesses, keeping credentials in-process
  and avoiding Windows process launch overhead.
- **Dispatcher-owned writer (`AB.Forge.Writer`):** Write operations
  (`create_pull_request`, `create_comment`, `merge_pull_request`) execute only
  through a dispatcher-owned `AB.Forge.Writer` process. Read operations use a
  separate read token loaded from `:read_token_source`.
- **Guarded merge:** `merge_pull_request/5` always sends the expected head SHA
  in the GitHub REST merge `sha` parameter so GitHub refuses the merge (`409`
  or `405`) if the branch head moved after review.
- **Rate-limit awareness (`AB.Forge.RateLimiter`):** Supervised process backed
  by supervisor-owned ETS state. Honours `Retry-After`, `x-ratelimit-remaining`,
  `x-ratelimit-reset`, and HTTP 403 secondary rate limits (>= 60 s default with
  exponential backoff, never using primary reset headers) with a bounded wait
  and negative-safe monotonic clock handling.
- **Mandatory journaled effects and safe reconciliation (`AB.Forge.Effects`):**
  Every write requires `:journal` and a stable `:intent_id`. Overlapping writes
  to the same target are serialized inside `AB.Forge.Writer`, and prior
  unresolved or ambiguous intents are refused until reconciled. Reconciliation
  returns `:unknown` (operator hold) when remote evidence is missing rather
  than assuming failure.
- **Bounded pagination with truncation visibility (`AB.Forge.Pagination`):**
  Follows RFC 8288 `Link` `rel="next"` headers resolved against the current
  request URL on the configured origin up to `:max_pages`, returning
  `%AB.Forge.Page{}` (and `:truncated?` on `%AB.Forge.CombinedStatus{}`).

## Trust model and documented limits

The BEAM node is one trust domain. Only project code runs inside the VM.
Untrusted code (tool commands, external harnesses, model output) never runs in
the VM; it runs only as separate OS processes through `AB.Process`, which never
receive forge credentials.

Within the VM, forge tokens are loaded only from runtime application
configuration (`{:app_env, ...}`) passed by the dispatcher, never from OS
environment variables that `AB.Process` child processes could inherit. Tokens
are kept out of logs, telemetry, error terms, crash reports, and supervisor
child specifications. Write operations go through the dispatcher-owned
`AB.Forge.Writer`. Tokens are not hidden from other code running in the same VM
(for example via `:sys`, application env, or ETS inspection); that is a
documented limit, not a defect.

## Supervision tree (`AB.Forge.Supervisor`, `:rest_for_one`)

1. `Registry` (`:unique`) for dynamic forge helpers.
2. `DynamicSupervisor` for bounded write tasks executed by `AB.Forge.Writer`.
3. `AB.Forge.RateLimiter` (`GenServer`) managing bounded rate-limit windows in
   supervisor-owned ETS tables.
