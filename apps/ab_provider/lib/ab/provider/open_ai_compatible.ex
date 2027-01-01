defmodule AB.Provider.OpenAICompatible do
  @moduledoc "Chat Completions adapter for streaming one text and function-tool choice."

  @behaviour AB.Provider

  alias AB.Data.JSON
  alias AB.HTTPC.SSE.Event
  alias AB.Provider.{HTTP, Request, Turn}

  @doc "Streams one Chat Completions turn. Runtime options are described in the app README."
  @impl AB.Provider
  @spec turn(Request.t(), keyword()) :: AB.Provider.outcome()
  def turn(request, opts \\ []) do
    # A call that selects a destination must also override the other inherited URL option.
    opts =
      if Keyword.has_key?(opts, :endpoint) or Keyword.has_key?(opts, :base_url) do
        Keyword.merge([endpoint: nil, base_url: nil], opts)
      else
        opts
      end

    HTTP.run(__MODULE__, request, opts, &build/2, &decode/2, {:choices, MapSet.new(), false})
  end

  @doc "Returns an OpenRouter failover target for the supplied model ID."
  @spec openrouter_target(String.t()) :: AB.Provider.Failover.target()
  def openrouter_target(model) do
    {__MODULE__,
     [
       name: :openrouter,
       base_url: "https://openrouter.ai/api/v1",
       api_key_env: "OPENROUTER_API_KEY",
       model: model,
       include_usage: true,
       send_session_id: true
     ]}
  end

  @doc "Returns a CrowLLM failover target for the supplied model ID."
  @spec crowllm_target(String.t()) :: AB.Provider.Failover.target()
  def crowllm_target(model) do
    {__MODULE__,
     [
       name: :crowllm,
       base_url: "https://crowllm.com/v1",
       api_key_env: "CROWLLM_API_KEY",
       model: model,
       max_tokens_field: "max_tokens",
       include_usage: false
     ]}
  end

  defp build(request, opts) do
    key = Keyword.get(opts, :api_key)

    if is_nil(key) or HTTP.valid_key?(key) do
      with {:ok, endpoint} <- endpoint(opts),
           {:ok, effort} <- effort(request, endpoint, opts),
           {:ok, session_headers} <- session_headers(endpoint, opts),
           include_usage when is_boolean(include_usage) <- Keyword.get(opts, :include_usage, true),
           max_tokens_field when max_tokens_field in ["max_tokens", "max_completion_tokens"] <-
             Keyword.get(opts, :max_tokens_field, "max_completion_tokens") do
        payload = %{
          "model" => request.model,
          max_tokens_field => request.max_tokens,
          "stream" => true,
          "messages" => Enum.map(request.messages, &message/1)
        }

        payload =
          if include_usage,
            do: Map.put(payload, "stream_options", %{"include_usage" => true}),
            else: payload

        payload =
          if request.tools == [],
            do: payload,
            else: Map.put(payload, "tools", Enum.map(request.tools, &tool/1))

        headers = [{"content-type", "application/json"}, {"accept", "text/event-stream"}]
        headers = session_headers ++ headers
        headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers

        {:ok, [url: endpoint, headers: headers], Map.merge(payload, effort)}
      else
        {:error, _} = error -> error
        _ -> HTTP.invalid(:invalid_chat_options)
      end
    else
      HTTP.auth_error()
    end
  end

  defp endpoint(opts) do
    case Keyword.get(opts, :endpoint) do
      nil -> chat_url(Keyword.get(opts, :base_url))
      endpoint -> {:ok, endpoint}
    end
  end

  defp chat_url(base_url) when is_binary(base_url) do
    case URI.new(base_url) do
      {:ok, %URI{query: nil, fragment: nil} = uri} ->
        path = String.trim_trailing(uri.path || "", "/") <> "/chat/completions"
        {:ok, URI.to_string(%{uri | path: path})}

      _ ->
        HTTP.invalid(:invalid_endpoint)
    end
  end

  defp chat_url(_), do: HTTP.invalid(:invalid_endpoint)

  defp session_headers(endpoint, opts) do
    case Keyword.get(opts, :session_id) do
      nil ->
        {:ok, []}

      session_id when is_binary(session_id) ->
        if valid_session_id?(session_id) do
          if Keyword.get(opts, :send_session_id, false) or openrouter_endpoint?(endpoint),
            do: {:ok, [{"x-session-id", session_id}]},
            else: {:ok, []}
        else
          HTTP.invalid(:invalid_chat_options)
        end

      _ ->
        HTTP.invalid(:invalid_chat_options)
    end
  end

  defp valid_session_id?(id) do
    byte_size(id) in 1..128 and not String.match?(id, ~r/[\x00-\x1F\x7F]/)
  end

  defp openrouter_endpoint?(endpoint) when is_binary(endpoint) do
    case URI.new(endpoint) do
      {:ok, %URI{host: host}} when is_binary(host) ->
        down = String.downcase(host)
        down == "openrouter.ai" or String.ends_with?(down, ".openrouter.ai")

      _ ->
        false
    end
  end

  defp openrouter_endpoint?(_), do: false

  defp effort(%{reasoning_effort: nil}, _endpoint, _opts), do: {:ok, %{}}

  defp effort(request, endpoint, opts) do
    cond do
      openrouter_endpoint?(endpoint) and request.reasoning_effort == :none ->
        {:ok, %{"reasoning" => %{"enabled" => false}}}

      request.reasoning_effort == :none ->
        {:ok, %{}}

      openrouter_endpoint?(endpoint) and
          request.reasoning_effort in [:minimal, :low, :medium, :high] ->
        {:ok, %{"reasoning" => %{"effort" => Atom.to_string(request.reasoning_effort)}}}

      (request.model in Keyword.get(opts, :reasoning_models, []) or
         Keyword.get(opts, :allow_reasoning_effort, false)) and
          request.reasoning_effort != :max ->
        {:ok, %{"reasoning_effort" => Atom.to_string(request.reasoning_effort)}}

      true ->
        HTTP.invalid(:unsupported_reasoning_effort)
    end
  end

  defp message({:assistant, content}) do
    {text, rest} = Enum.split_with(content, &is_binary/1)

    {reasoning, calls} =
      Enum.split_with(rest, fn item -> is_map(item) and Map.has_key?(item, "reasoning") end)

    message = %{
      "role" => "assistant",
      "content" => if(text == [], do: nil, else: Enum.join(text))
    }

    message =
      case reasoning do
        [] -> message
        blocks -> Map.put(message, "reasoning_content", Enum.map_join(blocks, & &1["reasoning"]))
      end

    if calls == [] do
      message
    else
      Map.put(message, "tool_calls", Enum.map(calls, &call/1))
    end
  end

  defp message({:tool_result, id, text}),
    do: %{"role" => "tool", "tool_call_id" => id, "content" => text}

  defp message({:user, parts}) when is_list(parts) do
    encoded =
      Enum.map(parts, fn
        %{"image_url" => url} -> %{"type" => "image_url", "image_url" => %{"url" => url}}
        text when is_binary(text) -> %{"type" => "text", "text" => text}
      end)

    %{"role" => "user", "content" => encoded}
  end

  defp message({role, text}), do: %{"role" => Atom.to_string(role), "content" => text}

  defp call(%{"id" => id, "tool" => name, "arguments" => arguments}) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => JSON.encode!(arguments)}
    }
  end

  defp tool(%{"name" => name, "description" => description, "input_schema" => schema}) do
    %{
      "type" => "function",
      "function" => %{"name" => name, "description" => description, "parameters" => schema}
    }
  end

  defp decode(event, phase) do
    cond do
      event.event == "error" ->
        case Event.decode_json_object(event) do
          {:ok, %{"error" => error} = payload} when is_map(error) ->
            stream_error(error, payload, event.retry)

          {:ok, error} ->
            stream_error(error, error, event.retry)

          _ ->
            Turn.malformed()
        end

      Event.done_sentinel?(event) ->
        case phase do
          {:await_done, stop} -> {:stop, [{:message_stop, stop}], :done}
          _ -> Turn.malformed()
        end

      true ->
        with {:ok, payload} <- Event.decode_json_object(event) do
          dispatch(payload, phase, event.retry)
        else
          _ -> Turn.malformed()
        end
    end
  end

  defp dispatch(%{"error" => error} = payload, _, retry) when is_map(error),
    do: stream_error(error, payload, retry)

  defp dispatch(%{"choices" => []} = payload, phase, _retry) do
    with {:ok, events} <- usage(Map.get(payload, "usage")), do: {:next, events, phase}
  end

  # OpenRouter backends (for example BaseTen) emit a trailing usage chunk that
  # repeats an empty-delta choice with finish_reason after the stop chunk.
  defp dispatch(
         %{"choices" => [%{"index" => 0, "delta" => delta}]} = payload,
         {:await_done, _stop} = phase,
         _retry
       )
       when is_map(delta) do
    if error_frame_has_output?(payload) do
      Turn.malformed()
    else
      with {:ok, events} <- usage(Map.get(payload, "usage")), do: {:next, events, phase}
    end
  end

  defp dispatch(
         %{"choices" => [%{"index" => 0, "delta" => delta} = choice]} = payload,
         {:choices, seen, refused?},
         _retry
       )
       when is_map(delta) do
    with {:ok, text, refusal_delta?} <- text_events(delta),
         {:ok, tools, next_seen} <- tool_events(Map.get(delta, "tool_calls"), seen),
         {:ok, usage} <- usage(Map.get(payload, "usage")) do
      events = text ++ tools ++ usage
      refused? = refused? or refusal_delta?

      case Map.get(choice, "finish_reason") do
        "error" ->
          HTTP.provider_error(%{}, nil)

        nil ->
          {:next, events, {:choices, next_seen, refused?}}

        reason when is_binary(reason) ->
          stops = next_seen |> Enum.sort() |> Enum.map(&{:tool_use_stop, &1})
          stop = if refused? and reason == "stop", do: :refusal, else: stop_reason(reason)
          {:next, events ++ stops, {:await_done, stop}}

        _ ->
          Turn.malformed()
      end
    end
  end

  defp dispatch(_, _, _), do: Turn.malformed()

  defp stream_error(error, payload, retry) do
    {:error, translated} = HTTP.provider_error(error, retry)

    if translated.outcome == :not_processed and error_frame_has_output?(payload) do
      {:error, %{translated | outcome: :unknown}}
    else
      {:error, translated}
    end
  end

  defp error_frame_has_output?(%{"choices" => choices}) when is_list(choices) do
    Enum.any?(choices, fn
      %{"delta" => %{} = delta} ->
        Enum.any?(["content", "refusal", "tool_calls", "function_call"], fn key ->
          Map.get(delta, key) not in [nil, "", []]
        end)

      _ ->
        true
    end)
  end

  defp error_frame_has_output?(%{"choices" => _}), do: true
  defp error_frame_has_output?(_), do: false

  defp text_events(delta) do
    reasoning_ev =
      case Map.get(delta, "reasoning_content") || Map.get(delta, "reasoning") do
        r when is_binary(r) and r != "" -> [{:reasoning_delta, r}]
        _ -> []
      end

    case {Map.get(delta, "content"), Map.get(delta, "refusal")} do
      {text, refusal} when text in [nil, ""] and refusal in [nil, ""] ->
        {:ok, reasoning_ev, false}

      {text, refusal} when is_binary(text) and refusal in [nil, ""] ->
        {:ok, reasoning_ev ++ [{:text_delta, text}], false}

      {text, refusal} when text in [nil, ""] and is_binary(refusal) ->
        {:ok, reasoning_ev ++ [{:text_delta, refusal}], true}

      _ ->
        Turn.malformed()
    end
  end

  defp tool_events(nil, seen), do: {:ok, [], seen}

  defp tool_events(calls, seen) when is_list(calls) do
    Enum.reduce_while(calls, {:ok, [], seen}, fn call, {:ok, events, acc} ->
      case tool_events_for_call(call, acc) do
        {:ok, next_events, next_seen} ->
          {:cont, {:ok, Enum.reverse(next_events, events), next_seen}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, events, next_seen} -> {:ok, Enum.reverse(events), next_seen}
      error -> error
    end
  end

  defp tool_events(_, _), do: Turn.malformed()

  defp tool_events_for_call(%{"index" => index, "function" => function} = call, seen)
       when is_integer(index) and index >= 0 and is_map(function) do
    with true <- Map.get(call, "type", "function") in ["function", nil],
         {:ok, args} <- argument_events(index, Map.get(function, "arguments")) do
      if MapSet.member?(seen, index) do
        if is_nil(Map.get(call, "id")) and is_nil(Map.get(function, "name")) do
          {:ok, args, seen}
        else
          Turn.malformed()
        end
      else
        {:ok,
         [{:tool_use_start, index, Map.get(call, "id"), Map.get(function, "name"), nil} | args],
         MapSet.put(seen, index)}
      end
    else
      false -> Turn.malformed()
      {:error, _} = error -> error
    end
  end

  defp tool_events_for_call(_, _), do: Turn.malformed()

  defp argument_events(_index, value) when value in [nil, ""], do: {:ok, []}

  defp argument_events(index, value) when is_binary(value),
    do: {:ok, [{:tool_input_delta, index, value}]}

  defp argument_events(_, _), do: Turn.malformed()

  defp usage(nil), do: {:ok, []}

  defp usage(%{"prompt_tokens" => prompt, "completion_tokens" => completion} = counts)
       when is_integer(prompt) and is_integer(completion) do
    details = Map.get(counts, "prompt_tokens_details") || %{}
    written = cache_count(Map.get(counts, "cache_creation_input_tokens"))

    with %{} <- details,
         read when is_integer(read) <-
           cache_count(
             Map.get(details, "cached_tokens", Map.get(counts, "prompt_cache_hit_tokens"))
           ),
         true <-
           is_integer(written) and read >= 0 and written >= 0 and prompt >= read + written and
             completion >= 0 do
      usage = %{
        input_tokens: prompt - read - written,
        output_tokens: completion,
        cache_read_tokens: read,
        cache_write_tokens: written
      }

      usage =
        case get_in(counts, ["completion_tokens_details", "reasoning_tokens"]) do
          rt when is_integer(rt) and rt >= 0 -> Map.put(usage, :reasoning_tokens, rt)
          _ -> usage
        end

      usage =
        case Map.get(counts, "cost") do
          cost when is_number(cost) and cost >= 0 -> Map.put(usage, :provider_reported_cost, cost)
          _ -> usage
        end

      {:ok, [{:usage, usage}]}
    else
      _ -> Turn.malformed()
    end
  end

  defp usage(_), do: Turn.malformed()

  defp cache_count(nil), do: 0
  defp cache_count(count), do: count

  defp stop_reason("stop"), do: :end_turn
  defp stop_reason("length"), do: :max_tokens
  defp stop_reason("tool_calls"), do: :tool_use
  defp stop_reason("content_filter"), do: :refusal
  defp stop_reason(_), do: :unknown
end
