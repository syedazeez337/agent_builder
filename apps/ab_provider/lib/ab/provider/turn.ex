defmodule AB.Provider.Turn do
  @moduledoc false

  alias AB.Data.JSON
  alias AB.Observe.{Log, Telemetry}
  alias AB.Provider.{Error, Input, Request, Result, Usage}

  @max_bytes 8 * 1024 * 1024
  @max_events 100_000
  @max_argument_bytes 1024 * 1024

  defstruct callback: nil,
            rates: nil,
            usage: nil,
            content: [],
            tools: %{},
            tool_ids: MapSet.new(),
            open_tools: 0,
            bytes: 0,
            events: 0,
            phase: :streaming

  @type t :: %__MODULE__{}
  @type command ::
          {:text_delta, String.t()}
          | {:reasoning_delta, String.t()}
          | {:tool_use_start, AB.Provider.index(), String.t(), String.t()}
          | {:tool_use_start, AB.Provider.index(), String.t(), String.t(), map() | nil}
          | {:tool_input_delta, AB.Provider.index(), String.t()}
          | {:tool_use_stop, AB.Provider.index()}
          | {:usage, map()}
          | {:message_stop, AB.Provider.stop_reason()}

  @run_event [:ab, :provider, :turn, :run]

  @spec run(module(), Request.t(), keyword(), (t() -> AB.Provider.outcome())) ::
          AB.Provider.outcome()
  def run(provider, request, opts, fun) do
    Log.with_context(%{rung: 7}, fn ->
      started = System.monotonic_time()
      metadata = %{provider: provider}
      Telemetry.execute(@run_event ++ [:start], %{system_time: System.system_time()}, metadata)

      try do
        callback = Keyword.get(opts, :on_event)

        result =
          with :ok <- Input.validate(request),
               {:ok, rates} <- Usage.rates(Keyword.get(opts, :price_table, %{}), request.model),
               true <- is_nil(callback) or is_function(callback, 1) do
            fun.(%__MODULE__{callback: callback, rates: rates})
          else
            _ -> {:error, %Error{type: :invalid_request, reason: :invalid_turn}}
          end

        case result do
          {:error, %Error{} = error} ->
            emit(callback, {:error, error})

            Telemetry.execute([:ab, :provider, :turn, :failure], %{count: 1}, %{
              provider: provider,
              type: error.type,
              reason: error.reason
            })

          {:ok, %Result{usage: %Usage{} = usage}} ->
            measurements =
              usage
              |> Map.from_struct()
              |> Map.delete(:provider_reported_cost)
              |> Map.reject(fn {_key, value} -> is_nil(value) end)

            Telemetry.execute([:ab, :provider, :turn, :usage], measurements, %{provider: provider})

          {:ok, _} ->
            :ok
        end

        outcome = elem(result, 0)

        Telemetry.execute(
          @run_event ++ [:stop],
          %{duration: System.monotonic_time() - started},
          Map.put(metadata, :outcome, outcome)
        )

        result
      catch
        kind, reason ->
          # The callback may put arbitrary user data in an exception.
          Telemetry.execute(
            @run_event ++ [:exception],
            %{duration: System.monotonic_time() - started},
            Map.put(metadata, :kind, kind)
          )

          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  @spec push(t(), [command()]) :: {:ok, t()} | {:error, Error.t()}
  def push(state, commands) do
    Enum.reduce_while(commands, {:ok, state}, fn command, {:ok, acc} ->
      case apply_command(%{acc | events: acc.events + 1}, command) do
        {:ok, _} = next -> {:cont, next}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @spec finish(t()) :: AB.Provider.outcome()
  def finish(%{phase: :streaming}),
    do: {:error, %Error{type: :timeout_unknown_outcome, reason: :missing_message_stop}}

  def finish(%{phase: {:stopped, stop}} = state) do
    content =
      state.content
      |> Enum.reverse()
      |> Enum.map(fn
        {:text, parts} ->
          parts |> Enum.reverse() |> IO.iodata_to_binary()

        {:reasoning, parts} ->
          %{"reasoning" => parts |> Enum.reverse() |> IO.iodata_to_binary()}

        {:tool, index} ->
          {:closed, call} = Map.fetch!(state.tools, index)
          call
      end)

    emit(state.callback, {:message_stop, stop})
    {:ok, %Result{content: content, stop_reason: stop, usage: state.usage}}
  end

  @spec malformed() :: {:error, Error.t()}
  def malformed, do: {:error, %Error{type: :server_error, reason: :malformed_stream}}

  defp apply_command(%{events: count}, _) when count > @max_events, do: too_large()
  defp apply_command(%{phase: {:stopped, _}}, _), do: malformed()

  defp apply_command(state, {:text_delta, text} = event) when is_binary(text) do
    with {:ok, state} <- reserve(state, byte_size(text)) do
      case state.content do
        [{:text, current} | rest] ->
          publish(%{state | content: [{:text, [text | current]} | rest]}, event)

        content ->
          publish(%{state | content: [{:text, [text]} | content]}, event)
      end
    end
  end

  defp apply_command(state, {:reasoning_delta, text} = event) when is_binary(text) do
    with {:ok, state} <- reserve(state, byte_size(text)) do
      case state.content do
        [{:reasoning, current} | rest] ->
          publish(%{state | content: [{:reasoning, [text | current]} | rest]}, event)

        content ->
          publish(%{state | content: [{:reasoning, [text]} | content]}, event)
      end
    end
  end

  defp apply_command(state, {:tool_use_start, index, id, tool})
       when is_integer(index) and index >= 0 do
    apply_command(state, {:tool_use_start, index, id, tool, %{}})
  end

  defp apply_command(state, {:tool_use_start, index, id, tool, initial})
       when is_integer(index) and index >= 0 and is_binary(id) and byte_size(id) > 0 and
              is_binary(tool) and byte_size(tool) > 0 and (is_map(initial) or is_nil(initial)) do
    with false <- Map.has_key?(state.tools, index) or MapSet.member?(state.tool_ids, id),
         {:ok, encoded} <- Input.encode(initial || %{}),
         true <- byte_size(encoded) <= @max_argument_bytes,
         {:ok, state} <- reserve(state, byte_size(id) + byte_size(tool) + byte_size(encoded)) do
      state = %{
        state
        | content: [{:tool, index} | state.content],
          tools: Map.put(state.tools, index, {:open, id, tool, initial, [], 0}),
          tool_ids: MapSet.put(state.tool_ids, id),
          open_tools: state.open_tools + 1
      }

      publish(state, {:tool_use_start, index, id, tool})
    else
      {:error, _} = error -> error
      _ -> malformed()
    end
  end

  defp apply_command(state, {:tool_input_delta, index, text} = event) when is_binary(text) do
    with {:open, id, tool, initial, chunks, size} <- Map.get(state.tools, index),
         true <- text == "" or initial in [nil, %{}],
         size = size + byte_size(text),
         {:ok, state} <- reserve(state, byte_size(text), size) do
      if text == "" do
        {:ok, state}
      else
        publish(
          put_in(state.tools[index], {:open, id, tool, initial, [text | chunks], size}),
          event
        )
      end
    else
      {:error, _} = error -> error
      _ -> malformed()
    end
  end

  defp apply_command(state, {:tool_use_stop, index}) do
    with {:open, id, tool, initial, chunks, _} <- Map.get(state.tools, index),
         {:ok, arguments} <- arguments(chunks, initial) do
      call = %{"id" => id, "tool" => tool, "arguments" => arguments}

      state = %{
        state
        | tools: Map.put(state.tools, index, {:closed, call}),
          open_tools: state.open_tools - 1
      }

      publish(state, {:tool_use_stop, index, call})
    else
      _ -> malformed()
    end
  end

  defp apply_command(state, {:usage, counts}) when is_map(counts) do
    case Usage.update(state.usage, counts, state.rates) do
      {:ok, usage} -> publish(%{state | usage: usage}, {:usage, usage})
      :error -> malformed()
    end
  end

  defp apply_command(%{open_tools: 0} = state, {:message_stop, stop})
       when stop in [
              :end_turn,
              :tool_use,
              :max_tokens,
              :stop_sequence,
              :refusal,
              :pause_turn,
              :unknown
            ] do
    {:ok, %{state | phase: {:stopped, stop}}}
  end

  defp apply_command(_, _), do: malformed()

  defp arguments([], initial) when is_map(initial), do: {:ok, initial}

  defp arguments(chunks, _),
    do: chunks |> Enum.reverse() |> IO.iodata_to_binary() |> JSON.decode_object()

  defp reserve(state, bytes, argument_size \\ 0) do
    if state.bytes + bytes <= @max_bytes and argument_size <= @max_argument_bytes do
      {:ok, %{state | bytes: state.bytes + bytes}}
    else
      too_large()
    end
  end

  defp too_large, do: {:error, %Error{type: :server_error, reason: :response_too_large}}

  defp publish(state, event) do
    emit(state.callback, event)
    {:ok, state}
  end

  defp emit(callback, event) when is_function(callback, 1), do: callback.(event)
  defp emit(_, _), do: :ok
end
