# ab_provider

`AB.Provider` defines one model turn. Call `turn/2` on `AB.Provider.Mock`,
`AB.Provider.Anthropic`, or `AB.Provider.OpenAICompatible`. The adapters return
`{:ok, %AB.Provider.Result{}}` or `{:error, %AB.Provider.Error{}}`.

## Turn and tool loop

```elixir
alias AB.Provider.{Mock, Request}

{:ok, script} = Mock.load("apps/ab_provider/test/fixtures/tool_round_trip.json")

request = %Request{
  model: "fixture-model",
  messages: [{:user, "Look up Berlin"}],
  tools: [
    %{
      "name" => "lookup",
      "description" => "Look up a city",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"city" => %{"type" => "string"}},
        "required" => ["city"]
      }
    }
  ],
  max_tokens: 32
}

{:ok, %{content: [%{"id" => id} = call], stop_reason: :tool_use}} =
  Mock.turn(request, script: script)

history = request.messages ++ [{:assistant, [call]}, {:tool_result, id, "18 C"}]
{:ok, %{content: ["Berlin is 18 C."]}} = Mock.turn(%{request | messages: history}, script: script)
```

Assistant content contains strings and tool calls in response order. Tool calls use
the `AB.Data.Contracts` fields `"id"`, `"tool"`, and `"arguments"`. A tool
definition uses `"name"`, `"description"`, and `"input_schema"`. Validate the
call against the registered tool schema and permissions before executing it.

`:on_event` receives text deltas, tool starts, raw JSON argument deltas, tool stops
with decoded argument objects, cumulative usage snapshots, the final message stop,
or a tagged error. The callback runs synchronously in the caller. Keep it short
and run the turn in a supervised task when the caller handles other work. Wait for
the successful final result before acting on streamed tool calls.

The mock reads a version-1 JSON fixture bounded to 2 MiB and indexes its turns
by exact message history. JSON message and event arrays use the names from the
corresponding Elixir tuples. Tool stops contain the index, and the mock assembles
the argument object from preceding deltas. A scripted failure is
`["error", "rate_limited", 1000]` with the delay in milliseconds or JSON null.
The mock matches message history independently of model, tools, and usage prices.

## Runtime configuration

Set the adapter's keyword list under its module key in `:ab_provider` application
configuration. Values passed to `turn/2` override the runtime defaults. Select a
model ID in `Request.model` using deployment configuration. For example, in the
deploying application's `runtime.exs`:

```elixir
config :ab_provider, AB.Provider.Anthropic,
  api_key: System.get_env("ANTHROPIC_API_KEY"),
  reasoning_models: []

config :ab_provider, AB.Provider.OpenAICompatible,
  endpoint: System.get_env("OPENAI_COMPATIBLE_ENDPOINT"),
  api_key: System.get_env("OPENAI_COMPATIBLE_API_KEY"),
  reasoning_models: []
```

- `:endpoint` is the complete API URL. Anthropic defaults to the Messages API.
  OpenAI-compatible clients must configure a Chat Completions URL.
- `:api_key` is required for Anthropic and optional for OpenAI-compatible servers.
  Authenticated calls require HTTPS or an HTTP loopback URL. Redirects are disabled.
- `:reasoning_models` lists model IDs that accept effort configuration. Anthropic
  passes `output_config.effort` for the selected model. OpenAI-compatible endpoints
  receive `reasoning_effort`. Set only levels supported by the selected model.
- `:timeout_ms` defaults to 60,000. `:chunk_timeout_ms` defaults to 15,000.
  The transport deadline covers all attempts and retry delays. HTTP read, chunk,
  admission, and concurrency bounds are enforced by `AB.HTTPC`.
- `:max_retries` accepts 0 to 3 and defaults to 1. The adapter retries connection
  refusal before send after a short delay, and HTTP 429 or 529 with a valid
  `Retry-After` within the remaining deadline. Transport deadlines and interrupted
  streams return `:timeout_unknown_outcome`. Hold those turns for reconciliation.
- `:http_client` selects a named `AB.HTTPC.Supervisor` instance. The adapter
  defaults to the shared `AB.HTTPC` client.
- `:price_table` maps each configured model ID to rates for `:input_tokens`,
  `:output_tokens`, `:cache_read_tokens`, and `:cache_write_tokens`. Rates are
  integer nano-US dollars per token. A price of USD 3 per million tokens is a
  rate of 3000. Missing price entries leave `cost_nano_usd` as `nil`.
  Missing provider usage leaves `Result.usage` as `nil`.

## Compatibility and boundaries

The adapters support text and client tools. Anthropic accepts leading system
messages and uses Anthropic's cumulative usage fields. Reasoning traces,
citations, and server tools are outside this interface. OpenAI-compatible turns
support one choice, indexed function-tool calls, text or refusal deltas, and the
`[DONE]` marker. Function IDs and names must arrive in the first delta for each
tool. Set `:include_usage` to `false` for endpoints that reject
`stream_options.include_usage`. Set `:max_tokens_field` to `"max_tokens"` for
endpoints that require the legacy field. OpenAI prompt usage includes cache hits
and writes. The adapter subtracts both to produce mutually exclusive counts.
It supports `prompt_tokens_details.cached_tokens` or `prompt_cache_hit_tokens`,
and `cache_creation_input_tokens` when reported.

One supervised worker and reader task per stream come from `AB.HTTPC`. The
caller pulls SSE one event at a time and retains bounded turn state. The adapter
requires a provider terminal marker and clean HTTP completion. It closes the
stream on failure or callback exit. Rung 10 owns durable turn intent and
reconciliation across process and node restarts.

Provider telemetry under `[:ab, :provider, :turn, ...]` contains adapter names,
timing, retry status, usage totals, and classified failure metadata. Request and
response payloads, API keys, and remote error messages are excluded. Stock Finch
and Mint telemetry remains subject to the raw-header warning in
[ab_httpc's README](../ab_httpc/README.md#telemetry-and-secret-redaction-documented-limit).

## Tests

Run `mix test apps/ab_provider/test` from the umbrella root. The fixtures cover
both wire protocols, and adapter tests use supervised loopback servers.
The live Anthropic test is excluded by default. Set `ANTHROPIC_API_KEY` and
`ANTHROPIC_MODEL` and run `mix test apps/ab_provider/test/live_test.exs --include live`
to make one small request using a seeded tool transcript.
