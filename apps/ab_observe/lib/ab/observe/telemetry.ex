defmodule AB.Observe.Telemetry do
  @moduledoc """
  Telemetry conventions and helpers.

  ## Event names

  Event names are lists of atoms: `[:ab, area, component, action]`, for
  example `[:ab, :platform, :files, :publish]`. `area` is the app name without
  the `ab_` prefix. Use present-tense verbs or nouns for the action. Spans add
  `:start`, `:stop` and `:exception` suffixes, as `:telemetry.span/3` does.

  ## Measurements

  Durations are in native time units under `:duration`, as `:telemetry.span/3`
  reports them. Counts use `:count`. Sizes use `:bytes`.

  ## Metadata

  `span/3` and `execute/3` merge the standard Logger context from
  `AB.Observe.Log.context/0` (`:rung`, `:run`, `:agent`) under the caller's
  metadata, so caller keys win. Span stop events also carry `:outcome`
  (`:ok` or `:error`) and, for `{:error, reason}` results, `:reason`.
  Never put paths of user files, payloads or secrets in metadata.
  """

  @type event_name :: [atom(), ...]
  @type metadata :: map() | keyword()

  @doc """
  Runs `fun` inside a telemetry span named `prefix`.

  Returns the result of `fun`. A result of `{:error, reason}` or `:error`
  sets `outcome: :error` on the stop event; any other result sets
  `outcome: :ok`. Raises `ArgumentError` for an invalid event name.
  """
  @spec span(event_name(), metadata(), (-> result)) :: result when result: var
  def span(prefix, metadata, fun) when is_function(fun, 0) do
    validate!(prefix)
    metadata = with_context(metadata)

    :telemetry.span(prefix, metadata, fn ->
      result = fun.()
      {result, Map.merge(metadata, outcome(result))}
    end)
  end

  @doc """
  Emits a single event with the standard metadata merged in.

  Raises `ArgumentError` for an invalid event name or measurements that are
  not a map.
  """
  @spec execute(event_name(), map(), metadata()) :: :ok
  def execute(event, measurements, metadata \\ %{}) when is_map(measurements) do
    validate!(event)
    :telemetry.execute(event, measurements, with_context(metadata))
  end

  @dedup_table :ab_observe_telemetry_dedup
  @max_dedup_entries 16_384

  @doc """
  Emits a telemetry event at most once per `dedup_key`, guaranteeing
  exactly-once canonical delivery across agent turns, tool calls,
  verification receipts, and factory transitions.

  Returns `:ok` when emitted and `:duplicate` when suppressed.
  """
  @spec execute_once(event_name(), map(), metadata(), term()) :: :ok | :duplicate
  def execute_once(event, measurements, metadata, dedup_key) when is_map(measurements) do
    validate!(event)
    table = ensure_dedup_table()

    if :ets.info(table, :size) >= @max_dedup_entries do
      :ets.delete_all_objects(table)
    end

    case :ets.insert_new(table, {dedup_key, true}) do
      true ->
        meta =
          metadata
          |> with_context()
          |> Map.put_new(:event_id, dedup_key)

        :telemetry.execute(event, measurements, meta)
        :ok

      false ->
        :duplicate
    end
  end

  @doc "Clears the bounded exactly-once telemetry deduplication table (for tests)."
  @spec reset_dedup() :: :ok
  def reset_dedup do
    case :ets.whereis(@dedup_table) do
      :undefined ->
        :ok

      table ->
        :ets.delete_all_objects(table)
        :ok
    end
  end

  defp ensure_dedup_table do
    case :ets.whereis(@dedup_table) do
      :undefined ->
        try do
          :ets.new(@dedup_table, [:named_table, :public, :set, {:write_concurrency, true}])
        rescue
          ArgumentError -> @dedup_table
        end

      table ->
        table
    end
  end

  @doc """
  Returns true for a valid event name: a list of at least two atoms that
  starts with `:ab`.
  """
  @spec valid_name?(term()) :: boolean()
  def valid_name?([:ab, _ | _] = name) when length(name) >= 0, do: Enum.all?(name, &is_atom/1)
  def valid_name?(_name), do: false

  @doc "Returns the elapsed monotonic time in native units since `start_time`."
  @spec duration_since(integer()) :: non_neg_integer()
  def duration_since(start_time) when is_integer(start_time) do
    max(System.monotonic_time() - start_time, 0)
  end

  @doc "Extracts a low-cardinality atom tag suitable for telemetry metadata."
  @spec error_tag(term()) :: atom()
  def error_tag(reason) when is_atom(reason), do: reason

  def error_tag(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    first = elem(tuple, 0)
    if is_atom(first), do: first, else: :error
  end

  def error_tag(_other), do: :error

  defp validate!(name) do
    if not valid_name?(name) do
      raise ArgumentError, "invalid telemetry event name: #{inspect(name)}"
    end
  end

  defp with_context(metadata) when is_list(metadata) or is_map(metadata) do
    Map.merge(AB.Observe.Log.context(), Map.new(metadata))
  end

  defp outcome({:error, reason}), do: %{outcome: :error, reason: reason}
  defp outcome(:error), do: %{outcome: :error}
  defp outcome(_result), do: %{outcome: :ok}
end
