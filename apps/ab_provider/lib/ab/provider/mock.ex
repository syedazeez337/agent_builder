defmodule AB.Provider.Mock do
  @moduledoc """
  Replays a versioned JSON script by exact message history. Scripts are immutable
  and safe to share across runs. A new history selects a new turn.
  """

  @behaviour AB.Provider

  alias AB.Data.JSON
  alias AB.Platform.Files
  alias AB.Provider.{Error, Input, Request, Turn}

  @opaque script :: %{required([list()]) => [list()]}
  @max_fixture_bytes 2 * 1024 * 1024

  @doc "Loads a bounded local fixture file."
  @spec load(Path.t()) :: {:ok, script()} | {:error, Error.t()}
  def load(path) do
    case Files.read(path, adapter: %Files.Adapter{read: &read_fixture/1}) do
      {:ok, binary} -> decode(binary)
      {:error, _} -> invalid(:unreadable_fixture)
    end
  end

  defp read_fixture(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_fixture_bytes + 1)) do
      {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  @doc "Decodes the versioned fixture format from JSON."
  @spec decode(binary()) :: {:ok, script()} | {:error, Error.t()}
  def decode(binary) do
    with {:ok, %{"version" => 1, "turns" => [_ | _] = turns}} <-
           JSON.decode_object(binary, max_bytes: @max_fixture_bytes) do
      Enum.reduce_while(turns, {:ok, %{}}, fn
        %{"messages" => history, "events" => [_ | _] = events}, {:ok, script}
        when is_list(history) and not is_map_key(script, history) ->
          {:cont, {:ok, Map.put(script, history, events)}}

        _, _ ->
          {:halt, invalid(:invalid_fixture)}
      end)
    else
      _ -> invalid(:invalid_fixture)
    end
  end

  @doc "Replays the matching fixture turn. Pass a loaded script as `:script`."
  @impl AB.Provider
  @spec turn(Request.t(), keyword()) :: AB.Provider.outcome()
  def turn(request, opts \\ []) do
    Turn.run(__MODULE__, request, opts, fn state ->
      with script when is_map(script) <- Keyword.get(opts, :script),
           {:ok, events} <- Map.fetch(script, Input.history(request)),
           {:ok, state} <- replay(events, state) do
        Turn.finish(state)
      else
        {:error, _} = error -> error
        _ -> invalid(:no_matching_turn)
      end
    end)
  end

  defp replay(events, state) do
    Enum.reduce_while(events, {:ok, state}, fn event, {:ok, acc} ->
      case push(acc, event) do
        {:ok, _} = success -> {:cont, success}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp push(state, ["text_delta", text]), do: Turn.push(state, [{:text_delta, text}])

  defp push(state, ["tool_use_start", index, id, name]),
    do: Turn.push(state, [{:tool_use_start, index, id, name}])

  defp push(state, ["tool_input_delta", index, input]),
    do: Turn.push(state, [{:tool_input_delta, index, input}])

  defp push(state, ["tool_use_stop", index]), do: Turn.push(state, [{:tool_use_stop, index}])

  defp push(state, ["usage", counts]) when is_map(counts) do
    keys = [:input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens]

    known =
      for key <- keys,
          Map.has_key?(counts, Atom.to_string(key)),
          into: %{},
          do: {key, Map.fetch!(counts, Atom.to_string(key))}

    if map_size(counts) == map_size(known),
      do: Turn.push(state, [{:usage, known}]),
      else: invalid(:invalid_fixture_event)
  end

  @stops [:end_turn, :tool_use, :max_tokens, :stop_sequence, :refusal, :pause_turn, :unknown]
  defp push(state, ["message_stop", stop]) do
    Turn.push(state, [{:message_stop, Enum.find(@stops, &(Atom.to_string(&1) == stop))}])
  end

  @error_types [
    :rate_limited,
    :overloaded,
    :invalid_request,
    :authentication,
    :timeout_unknown_outcome,
    :transport,
    :server_error
  ]
  defp push(_state, ["error", type, delay])
       when is_nil(delay) or (is_integer(delay) and delay >= 0) do
    case Enum.find(@error_types, &(Atom.to_string(&1) == type)) do
      nil -> invalid(:invalid_fixture_event)
      kind -> {:error, %Error{type: kind, reason: :scripted_error, retry_after_ms: delay}}
    end
  end

  defp push(_, _), do: invalid(:invalid_fixture_event)

  defp invalid(reason), do: {:error, %Error{type: :invalid_request, reason: reason}}
end
