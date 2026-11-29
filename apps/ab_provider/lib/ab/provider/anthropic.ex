defmodule AB.Provider.Anthropic do
  @moduledoc "Anthropic Messages API adapter for text and client-side tools."

  @behaviour AB.Provider

  alias AB.HTTPC.SSE.Event
  alias AB.Provider.{HTTP, Request, Turn}

  @endpoint "https://api.anthropic.com/v1/messages"
  @usage_fields %{
    "input_tokens" => :input_tokens,
    "output_tokens" => :output_tokens,
    "cache_read_input_tokens" => :cache_read_tokens,
    "cache_creation_input_tokens" => :cache_write_tokens
  }

  @doc "Streams one Messages turn. Runtime options are described in the app README."
  @impl AB.Provider
  @spec turn(Request.t(), keyword()) :: AB.Provider.outcome()
  def turn(request, opts \\ []) do
    HTTP.run(__MODULE__, request, opts, &build/2, &decode/2, :await_start)
  end

  defp build(request, opts) do
    key = Keyword.get(opts, :api_key)

    if HTTP.valid_key?(key) do
      {system, messages} = Enum.split_while(request.messages, &match?({:system, _}, &1))

      with true <- messages != [] and not Enum.any?(messages, &match?({:system, _}, &1)),
           {:ok, effort} <- effort(request, opts) do
        payload = %{
          "model" => request.model,
          "max_tokens" => request.max_tokens,
          "messages" => encode_messages(messages),
          "stream" => true
        }

        payload =
          case system do
            [] -> payload
            _ -> Map.put(payload, "system", Enum.map_join(system, "\n\n", &elem(&1, 1)))
          end

        tools = Enum.map(request.tools, &Map.take(&1, ["name", "description", "input_schema"]))
        payload = if tools == [], do: payload, else: Map.put(payload, "tools", tools)

        headers = [
          {"x-api-key", key},
          {"anthropic-version", "2023-06-01"},
          {"content-type", "application/json"},
          {"accept", "text/event-stream"}
        ]

        {:ok, [url: Keyword.get(opts, :endpoint, @endpoint), headers: headers],
         Map.merge(payload, effort)}
      else
        false -> HTTP.invalid(:system_message_position)
        {:error, _} = error -> error
      end
    else
      HTTP.auth_error()
    end
  end

  defp effort(%{reasoning_effort: nil}, _opts), do: {:ok, %{}}

  defp effort(request, opts) do
    if request.model in Keyword.get(opts, :reasoning_models, []) and
         request.reasoning_effort in [:low, :medium, :high, :xhigh, :max] do
      {:ok, %{"output_config" => %{"effort" => Atom.to_string(request.reasoning_effort)}}}
    else
      HTTP.invalid(:unsupported_reasoning_effort)
    end
  end

  defp encode_messages(messages) do
    messages
    |> Enum.chunk_by(&match?({:tool_result, _, _}, &1))
    |> Enum.flat_map(fn
      [{:tool_result, _, _} | _] = results ->
        blocks =
          Enum.map(results, fn {:tool_result, id, text} ->
            %{"type" => "tool_result", "tool_use_id" => id, "content" => text}
          end)

        [%{"role" => "user", "content" => blocks}]

      group ->
        Enum.map(group, &message/1)
    end)
  end

  defp message({:user, text}), do: %{"role" => "user", "content" => text}

  defp message({:assistant, blocks}),
    do: %{"role" => "assistant", "content" => Enum.map(blocks, &block/1)}

  defp block(text) when is_binary(text), do: %{"type" => "text", "text" => text}

  defp block(%{"id" => id, "tool" => name, "arguments" => input}),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp decode(event, phase) do
    with {:ok, payload} <- Event.decode_json_object(event) do
      if event.event == "error" do
        HTTP.provider_error(error_object(payload), event.retry)
      else
        dispatch(payload, phase, event.retry)
      end
    else
      _ -> Turn.malformed()
    end
  end

  defp dispatch(%{"type" => "error"} = payload, _, retry),
    do: HTTP.provider_error(error_object(payload), retry)

  defp dispatch(%{"type" => "ping"}, phase, _), do: {:next, [], phase}

  defp dispatch(%{"type" => "message_start", "message" => message}, :await_start, _)
       when is_map(message),
       do: with_usage(message, {:blocks, nil, -1})

  defp dispatch(
         %{"type" => "content_block_start", "index" => index, "content_block" => block},
         {:blocks, nil, previous},
         _
       )
       when is_integer(index) and index > previous and is_map(block) do
    case block do
      %{"type" => "text", "text" => text} when is_binary(text) ->
        events = if text == "", do: [], else: [{:text_delta, text}]
        {:next, events, {:blocks, :text, index}}

      %{"type" => "tool_use", "id" => id, "name" => name, "input" => input} ->
        {:next, [{:tool_use_start, index, id, name, input}], {:blocks, :tool, index}}

      %{"type" => type} when type not in ["text", "tool_use"] ->
        {:next, [], {:blocks, :ignored, index}}

      _ ->
        Turn.malformed()
    end
  end

  defp dispatch(
         %{"type" => "content_block_delta", "index" => index, "delta" => delta},
         {:blocks, kind, index} = phase,
         _
       ) do
    case {kind, delta} do
      {:text, %{"type" => "text_delta", "text" => text}} ->
        {:next, [{:text_delta, text}], phase}

      {:tool, %{"type" => "input_json_delta", "partial_json" => ""}} ->
        {:next, [], phase}

      {:tool, %{"type" => "input_json_delta", "partial_json" => input}} ->
        {:next, [{:tool_input_delta, index, input}], phase}

      {:text, %{"type" => "citations_delta"}} ->
        {:next, [], phase}

      {:ignored, %{"type" => _}} ->
        {:next, [], phase}

      _ ->
        Turn.malformed()
    end
  end

  defp dispatch(%{"type" => "content_block_stop", "index" => index}, {:blocks, kind, index}, _)
       when kind in [:text, :tool, :ignored] do
    commands = if kind == :tool, do: [{:tool_use_stop, index}], else: []
    {:next, commands, {:blocks, nil, index}}
  end

  defp dispatch(
         %{"type" => "message_delta", "delta" => delta} = payload,
         {:blocks, nil, index},
         _
       )
       when is_map(delta) do
    case Map.get(delta, "stop_reason") do
      nil -> with_usage(payload, {:blocks, nil, index})
      stop when is_binary(stop) -> with_usage(payload, {:await_stop, stop_reason(stop)})
      _ -> Turn.malformed()
    end
  end

  defp dispatch(
         %{"type" => "message_delta", "delta" => %{"stop_reason" => nil}} = payload,
         {:await_stop, _} = phase,
         _
       ),
       do: with_usage(payload, phase)

  defp dispatch(%{"type" => "message_stop"}, {:await_stop, stop}, _),
    do: {:stop, [{:message_stop, stop}], :done}

  defp dispatch(%{"type" => type}, phase, _)
       when is_binary(type) and
              type not in [
                "message_start",
                "content_block_start",
                "content_block_delta",
                "content_block_stop",
                "message_delta",
                "message_stop"
              ],
       do: {:next, [], phase}

  defp dispatch(_, _, _), do: Turn.malformed()

  defp with_usage(%{"usage" => usage}, phase) when is_map(usage) do
    counts =
      for {key, field} <- @usage_fields,
          {:ok, value} <- [Map.fetch(usage, key)],
          not is_nil(value),
          into: %{},
          do: {field, value}

    commands = if counts == %{}, do: [], else: [{:usage, counts}]
    {:next, commands, phase}
  end

  defp with_usage(%{"usage" => _}, _), do: Turn.malformed()
  defp with_usage(_, phase), do: {:next, [], phase}

  defp error_object(%{"error" => error}) when is_map(error), do: error
  defp error_object(_), do: %{}

  defp stop_reason("end_turn"), do: :end_turn
  defp stop_reason("tool_use"), do: :tool_use
  defp stop_reason("max_tokens"), do: :max_tokens
  defp stop_reason("stop_sequence"), do: :stop_sequence
  defp stop_reason("refusal"), do: :refusal
  defp stop_reason("pause_turn"), do: :pause_turn
  defp stop_reason(_), do: :unknown
end
