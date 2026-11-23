defmodule AB.Data.Telemetry do
  @moduledoc """
  Telemetry event definitions and helpers for `ab_data` module boundaries.

  Every emitted event carries monotonic duration or count measurements and
  low-cardinality metadata. Payloads, schema contents, and secrets are never
  included in telemetry metadata.

  ## Emitted events

    * `[:ab, :data, :json, :decode]` - measurements: `%{duration, bytes}`;
      metadata: `%{result, reason, reject_duplicate_keys}`.
    * `[:ab, :data, :json, :encode]` - measurements: `%{duration, bytes}`;
      metadata: `%{result, canonical, reason}`.
    * `[:ab, :data, :schema, :compile]` - measurements: `%{duration}`;
      metadata: `%{result, dialect, formats, reason}`.
    * `[:ab, :data, :schema, :validate]` - measurements: `%{duration, error_count}`;
      metadata: `%{result, reason}`.
    * `[:ab, :data, :schema, :isolated]` - measurements: `%{duration}`;
      metadata: `%{operation, result, reason}`.
    * `[:ab, :data, :contract, :validate]` - measurements: `%{duration}`;
      metadata: `%{contract, result, reason}`.
    * `[:ab, :data, :blob, :put]` - measurements: `%{duration, bytes}`;
      metadata: `%{result, status, source, reason}`.
    * `[:ab, :data, :blob, :get]` - measurements: `%{duration, bytes}`;
      metadata: `%{result, verify, reason}`.
    * `[:ab, :data, :blob, :stream]` - measurements: `%{duration, bytes}`;
      metadata: `%{result, verified, reason}`.
    * `[:ab, :data, :blob, :verify]` - measurements: `%{duration}`;
      metadata: `%{result, reason}`.
    * `[:ab, :data, :blob, :delete]` - measurements: `%{duration}`;
      metadata: `%{result, reason}`.
    * `[:ab, :data, :blob, :prune]` - measurements: `%{duration, removed}`;
      metadata: `%{result, reason}`.
    * `[:ab, :data, :blob, :retry]` - measurements: `%{attempt, delay_ms}`;
      metadata: `%{operation, reason}`.
    * `[:ab, :data, :blob, :cleanup_failed]` - measurements: `%{count}`;
      metadata: `%{operation, reason}`.
  """

  @events [
    [:ab, :data, :json, :decode],
    [:ab, :data, :json, :encode],
    [:ab, :data, :schema, :compile],
    [:ab, :data, :schema, :validate],
    [:ab, :data, :schema, :isolated],
    [:ab, :data, :contract, :validate],
    [:ab, :data, :blob, :put],
    [:ab, :data, :blob, :get],
    [:ab, :data, :blob, :stream],
    [:ab, :data, :blob, :verify],
    [:ab, :data, :blob, :delete],
    [:ab, :data, :blob, :prune],
    [:ab, :data, :blob, :retry],
    [:ab, :data, :blob, :cleanup_failed]
  ]

  @doc "Returns the list of `:telemetry` event names emitted by `ab_data`."
  @spec events() :: [[atom(), ...]]
  def events, do: @events

  @doc "Emits a `:telemetry` event with monotonic duration and metadata."
  @spec emit([atom(), ...], map(), map()) :: :ok
  def emit(event, measurements, metadata) when is_list(event) do
    :telemetry.execute(event, measurements, metadata)
  end

  @doc "Returns the elapsed monotonic time in native units since `start_time`."
  @spec duration_since(integer()) :: non_neg_integer()
  def duration_since(start_time) when is_integer(start_time) do
    max(System.monotonic_time() - start_time, 0)
  end

  @doc "Extracts a low-cardinality error tag suitable for telemetry metadata."
  @spec error_tag(term()) :: atom()
  def error_tag(reason) when is_atom(reason), do: reason

  def error_tag(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    first = elem(tuple, 0)
    if is_atom(first), do: first, else: :error
  end

  def error_tag(list) when is_list(list), do: :validation_failed
  def error_tag(_other), do: :error
end
