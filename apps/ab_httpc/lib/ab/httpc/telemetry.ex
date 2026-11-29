defmodule AB.HTTPC.Telemetry do
  @moduledoc """
  Telemetry events and secret-safe metadata helpers for `ab_httpc`.

  All events are emitted through `AB.Observe.Telemetry`, inheriting standard
  Logger context (`:rung`, `:run`, `:agent`). Request payloads, query strings,
  tokens, and secret headers are never included in telemetry metadata.

  ## Events emitted

    * `[:ab, :httpc, :request, :start]` - measurements: `%{system_time, monotonic_time}`;
      metadata: `%{host, method, mode}`.
    * `[:ab, :httpc, :request, :stop]` - measurements: `%{duration, bytes, attempts}`;
      metadata: `%{host, method, mode, outcome, status, error_type, reason}`.
    * `[:ab, :httpc, :request, :retry]` - measurements: `%{attempt, delay_ms}`;
      metadata: `%{host, method, reason}`.
    * `[:ab, :httpc, :stream, :start]` - measurements: `%{system_time, monotonic_time}`;
      metadata: `%{host, method, mode}`.
    * `[:ab, :httpc, :stream, :chunk]` - measurements: `%{bytes}`;
      metadata: `%{host, mode}`.
    * `[:ab, :httpc, :stream, :event]` - measurements: `%{bytes}`;
      metadata: `%{host, event_type, error_event}`.
    * `[:ab, :httpc, :stream, :stop]` - measurements: `%{duration, bytes, events}`;
      metadata: `%{host, method, mode, outcome, status, error_type, reason}`.
    * `[:ab, :httpc, :circuit_breaker, :transition]` - measurements: `%{count: 1}`;
      metadata: `%{host, from, to}`.
    * `[:ab, :httpc, :circuit_breaker, :rejected]` - measurements: `%{count: 1, remaining_ms}`;
      metadata: `%{host, state}`.
    * `[:ab, :httpc, :host_limits, :rate_limited]` - measurements: `%{count: 1, retry_after_ms}`;
      metadata: `%{host}`.
    * `[:ab, :httpc, :host_limits, :concurrency_rejected]` - measurements: `%{count: 1}`;
      metadata: `%{host, reason}`.
  """

  alias AB.Observe.Telemetry

  @sensitive_headers MapSet.new([
                       "authorization",
                       "proxy-authorization",
                       "x-api-key",
                       "api-key",
                       "x-auth-token",
                       "cookie",
                       "set-cookie"
                     ])

  @events [
    [:ab, :httpc, :request, :start],
    [:ab, :httpc, :request, :stop],
    [:ab, :httpc, :request, :retry],
    [:ab, :httpc, :stream, :start],
    [:ab, :httpc, :stream, :chunk],
    [:ab, :httpc, :stream, :event],
    [:ab, :httpc, :stream, :stop],
    [:ab, :httpc, :circuit_breaker, :transition],
    [:ab, :httpc, :circuit_breaker, :rejected],
    [:ab, :httpc, :host_limits, :rate_limited],
    [:ab, :httpc, :host_limits, :concurrency_rejected]
  ]

  @doc "Returns the list of `:telemetry` event names emitted by `ab_httpc`."
  @spec events() :: [[atom(), ...]]
  def events, do: @events

  @doc "Emits a single `:telemetry` event through `AB.Observe.Telemetry`."
  @spec emit([atom(), ...], map(), map()) :: :ok
  def emit(event, measurements, metadata \\ %{})
      when is_list(event) and is_map(measurements) and is_map(metadata) do
    Telemetry.execute(event, measurements, metadata)
  end

  @doc "Returns elapsed native monotonic duration since `started`."
  @spec duration_since(integer()) :: non_neg_integer()
  def duration_since(started) when is_integer(started) do
    max(System.monotonic_time() - started, 0)
  end

  @doc "Extracts a low-cardinality atom tag for telemetry metadata."
  @spec error_tag(term()) :: atom()
  def error_tag(reason) when is_atom(reason), do: reason

  def error_tag(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    first = elem(tuple, 0)
    if is_atom(first), do: first, else: :error
  end

  def error_tag(_other), do: :error

  @doc """
  Redacts values of sensitive headers (`authorization`, `x-api-key`, `cookie`,
  and similar) before storing or reporting headers in diagnostics or errors.
  """
  @spec redact_headers(%{optional(String.t()) => [String.t()]}) ::
          %{optional(String.t()) => [String.t()]}
  def redact_headers(headers) when is_map(headers) do
    Map.new(headers, fn {name, values} ->
      lower = String.downcase(name)

      if MapSet.member?(@sensitive_headers, lower) do
        {lower, ["[REDACTED]"]}
      else
        {lower, values}
      end
    end)
  end
end
