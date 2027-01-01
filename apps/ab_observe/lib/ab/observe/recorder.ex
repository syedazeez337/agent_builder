defmodule AB.Observe.Recorder do
  @moduledoc """
  Bounded runtime telemetry recorder for agent and factory runs.

  Attaches to `[:ab, ...]` telemetry events, aggregates per-run metrics
  (wall time, steps, tool calls by tool name, tool errors, tokens, cache hit
  ratio, USD cost, and event counts), and optionally publishes a JSONL trace
  via `AB.Platform.Files`.

  Memory is bounded by `@max_trace_events` and a `max_heap_size` process limit.
  """

  use GenServer

  alias AB.Platform.Files

  @max_trace_events 4_000
  @heap_limit 4_000_000

  @default_events [
    [:ab, :harness, :discover],
    [:ab, :harness, :run, :start],
    [:ab, :harness, :run, :stop],
    [:ab, :harness, :event],
    [:ab, :process, :start],
    [:ab, :process, :exit],
    [:ab, :process, :cancel],
    [:ab, :workspace, :create, :stop],
    [:ab, :workspace, :remove, :stop],
    [:ab, :provider, :request, :stop],
    [:ab, :factory, :experiment, :issue, :start],
    [:ab, :factory, :experiment, :issue, :stop]
  ]

  @type summary :: %{
          run_id: String.t() | nil,
          wall_ms: non_neg_integer(),
          event_count: non_neg_integer(),
          dropped_trace_events: non_neg_integer(),
          steps: non_neg_integer(),
          tool_calls_total: non_neg_integer(),
          tool_calls_by_name: %{optional(String.t()) => non_neg_integer()},
          tool_errors: non_neg_integer(),
          tool_duration_ms_total: non_neg_integer(),
          errors: [String.t()],
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          reasoning_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          cache_hit_ratio: float() | nil,
          cost_usd: float(),
          telemetry_counts: %{optional(String.t()) => non_neg_integer()}
        }

  @doc "Returns the default list of `[:ab, ...]` telemetry events observed."
  @spec default_events() :: [[atom()]]
  def default_events, do: @default_events

  @doc """
  Starts a linked telemetry recorder process.

  Options:
    * `:run_id` - optional run identifier filter for harness events.
    * `:events` - telemetry event list (default `default_events/0`).
    * `:trace_path` - optional path where a JSONL trace is written on `stop/1`.
    * `:max_trace_events` - max JSONL trace entries kept in memory (default 4000).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts,
      spawn_opt: [
        max_heap_size: %{size: @heap_limit, kill: true, error_logger: false},
        message_queue_data: :off_heap
      ]
    )
  end

  @doc "Returns a live metrics snapshot without stopping the recorder."
  @spec snapshot(pid()) :: summary()
  def snapshot(pid) when is_pid(pid) do
    GenServer.call(pid, :snapshot, 5_000)
  end

  @doc "Detaches telemetry, writes optional JSONL trace, stops the recorder, and returns summary."
  @spec stop(pid()) :: {:ok, summary()} | {:error, term()}
  def stop(pid) when is_pid(pid) do
    GenServer.call(pid, :stop_and_flush, 10_000)
  end

  @doc false
  @spec handle_telemetry([atom()], map(), map(), %{pid: pid(), run_id: String.t() | nil}) :: :ok
  def handle_telemetry(event, measurements, metadata, %{pid: pid, run_id: run_id}) do
    if matching_run?(event, metadata, run_id) do
      send(
        pid,
        {:telemetry_event, System.monotonic_time(:millisecond), event, measurements, metadata}
      )
    end

    :ok
  end

  @impl true
  def init(opts) do
    run_id = Keyword.get(opts, :run_id)
    events = Keyword.get(opts, :events, @default_events)
    trace_path = Keyword.get(opts, :trace_path)
    max_trace = Keyword.get(opts, :max_trace_events, @max_trace_events)

    Process.set_label({:ab_observe_recorder, run_id || :global})
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        &__MODULE__.handle_telemetry/4,
        %{pid: self(), run_id: run_id}
      )

    state = %{
      handler_id: handler_id,
      run_id: run_id,
      trace_path: trace_path,
      max_trace: max_trace,
      started_ms: System.monotonic_time(:millisecond),
      event_count: 0,
      seen_event_ids: MapSet.new(),
      dropped_trace_events: 0,
      trace: [],
      steps: 0,
      tool_calls_total: 0,
      tool_calls_by_name: %{},
      tool_errors: 0,
      tool_duration_ms_total: 0,
      errors: [],
      input_tokens: 0,
      output_tokens: 0,
      reasoning_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0,
      cost_usd: 0.0,
      telemetry_counts: %{}
    }

    {:ok, state}
  end

  @impl true
  def handle_info({:telemetry_event, now_ms, event, measurements, metadata}, state) do
    event_id = Map.get(metadata, :event_id)

    if not is_nil(event_id) and MapSet.member?(state.seen_event_ids, event_id) do
      {:noreply, state}
    else
      seen =
        cond do
          is_nil(event_id) ->
            state.seen_event_ids

          MapSet.size(state.seen_event_ids) >= state.max_trace ->
            MapSet.new([event_id])

          true ->
            MapSet.put(state.seen_event_ids, event_id)
        end

      event_key = Enum.map_join(event, ".", &Atom.to_string/1)
      offset_ms = max(now_ms - state.started_ms, 0)

      state =
        %{state | seen_event_ids: seen}
        |> Map.update!(:event_count, &(&1 + 1))
        |> Map.update!(:telemetry_counts, &Map.update(&1, event_key, 1, fn c -> c + 1 end))
        |> accumulate_metrics(event, metadata)
        |> maybe_append_trace(offset_ms, event_key, measurements, metadata)

      {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply, build_summary(state), state}
  end

  def handle_call(:stop_and_flush, _from, state) do
    _ = :telemetry.detach(state.handler_id)
    summary = build_summary(state)

    reply =
      case flush_trace(state.trace_path, state.trace) do
        :ok -> {:ok, summary}
        {:error, reason} -> {:error, {:trace_write_failed, reason, summary}}
      end

    {:stop, :normal, reply, %{state | trace: []}}
  end

  @impl true
  def terminate(_reason, state) do
    _ = :telemetry.detach(state.handler_id)
    :ok
  end

  defp matching_run?(_event, _metadata, nil), do: true

  defp matching_run?([:ab, :harness | _], metadata, run_id) when is_map(metadata) do
    case Map.get(metadata, :run_id) do
      nil -> true
      ^run_id -> true
      _other -> false
    end
  end

  defp matching_run?(_event, _metadata, _run_id), do: true

  defp accumulate_metrics(state, [:ab, :harness, :event], %{type: :status, payload: payload})
       when is_map(payload) do
    if payload["type"] == "step_start" do
      %{state | steps: state.steps + 1}
    else
      state
    end
  end

  defp accumulate_metrics(state, [:ab, :harness, :event], %{type: :tool_call, payload: payload})
       when is_map(payload) do
    tool = payload["tool"] || "unknown"
    status = payload["status"]
    dur = if is_integer(payload["duration_ms"]), do: payload["duration_ms"], else: 0

    %{
      state
      | tool_calls_total: state.tool_calls_total + 1,
        tool_calls_by_name: Map.update(state.tool_calls_by_name, tool, 1, &(&1 + 1)),
        tool_errors: state.tool_errors + if(status in ["error", "failed"], do: 1, else: 0),
        tool_duration_ms_total: state.tool_duration_ms_total + dur
    }
  end

  defp accumulate_metrics(state, [:ab, :harness, :event], %{type: :usage, payload: payload})
       when is_map(payload) do
    %{
      state
      | input_tokens: state.input_tokens + int_or_zero(payload["input_tokens"]),
        output_tokens: state.output_tokens + int_or_zero(payload["output_tokens"]),
        reasoning_tokens: state.reasoning_tokens + int_or_zero(payload["reasoning_tokens"]),
        cache_read_tokens: state.cache_read_tokens + int_or_zero(payload["cache_read_tokens"]),
        cache_write_tokens: state.cache_write_tokens + int_or_zero(payload["cache_write_tokens"]),
        cost_usd: Float.round(state.cost_usd + float_or_zero(payload["cost_usd"]), 8)
    }
  end

  defp accumulate_metrics(state, [:ab, :harness, :event], %{type: :error, payload: payload})
       when is_map(payload) do
    msg = payload["message"] || "harness error"

    if length(state.errors) < 50 do
      %{state | errors: [String.slice(to_string(msg), 0, 240) | state.errors]}
    else
      state
    end
  end

  defp accumulate_metrics(state, _event, _metadata), do: state

  defp maybe_append_trace(%{trace_path: nil} = state, _offset_ms, _key, _meas, _meta), do: state

  defp maybe_append_trace(state, offset_ms, event_key, measurements, metadata) do
    if length(state.trace) < state.max_trace do
      entry = %{
        "t_ms" => offset_ms,
        "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "event" => event_key,
        "measurements" => sanitize_map(measurements),
        "metadata" => sanitize_map(metadata)
      }

      %{state | trace: [entry | state.trace]}
    else
      %{state | dropped_trace_events: state.dropped_trace_events + 1}
    end
  end

  defp flush_trace(nil, _trace), do: :ok

  defp flush_trace(path, trace) when is_binary(path) do
    lines =
      trace
      |> Enum.reverse()
      |> Enum.map_join("\n", &JSON.encode!/1)

    content = if lines == "", do: "", else: lines <> "\n"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, _} <- Files.write(path, content) do
      :ok
    end
  end

  defp build_summary(state) do
    wall_ms = max(System.monotonic_time(:millisecond) - state.started_ms, 0)
    total_prompt = state.input_tokens + state.cache_read_tokens

    cache_hit_ratio =
      if total_prompt > 0 do
        Float.round(state.cache_read_tokens / total_prompt, 4)
      else
        nil
      end

    %{
      run_id: state.run_id,
      wall_ms: wall_ms,
      event_count: state.event_count,
      dropped_trace_events: state.dropped_trace_events,
      steps: state.steps,
      tool_calls_total: state.tool_calls_total,
      tool_calls_by_name: state.tool_calls_by_name,
      tool_errors: state.tool_errors,
      tool_duration_ms_total: state.tool_duration_ms_total,
      errors: Enum.reverse(state.errors),
      input_tokens: state.input_tokens,
      output_tokens: state.output_tokens,
      reasoning_tokens: state.reasoning_tokens,
      cache_read_tokens: state.cache_read_tokens,
      cache_write_tokens: state.cache_write_tokens,
      cache_hit_ratio: cache_hit_ratio,
      cost_usd: state.cost_usd,
      telemetry_counts: state.telemetry_counts
    }
  end

  defp sanitize_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), sanitize_val(v)} end)
  end

  defp sanitize_map(_), do: %{}

  defp sanitize_val(v) when is_binary(v), do: String.slice(v, 0, 240)
  defp sanitize_val(v) when is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v), do: v
  defp sanitize_val(v) when is_atom(v), do: Atom.to_string(v)
  defp sanitize_val(v) when is_map(v), do: sanitize_map(v)
  defp sanitize_val(v) when is_list(v), do: Enum.take(v, 20) |> Enum.map(&sanitize_val/1)
  defp sanitize_val(v), do: inspect(v, limit: 8, printable_limit: 120)

  defp int_or_zero(v) when is_integer(v) and v >= 0, do: v
  defp int_or_zero(_), do: 0

  defp float_or_zero(v) when is_number(v) and v >= 0, do: v * 1.0
  defp float_or_zero(_), do: 0.0
end
