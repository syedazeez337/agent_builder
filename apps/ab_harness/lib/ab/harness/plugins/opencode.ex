defmodule AB.Harness.Plugins.OpenCode do
  @moduledoc """
  Optional external worker-engine plugin for OpenCode (`opencode`).

  Runs `opencode run --format json --dir <worktree> [--auto] [-m <model>] <task>`
  via `AB.Process` (no shell strings) and parses its JSONL event stream into
  normalized `AB.Harness.Event`s and a schema-valid `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "opencode"
  @min_version "1.0.0"

  @impl true
  def id, do: "opencode"

  @impl true
  def capabilities do
    %Plugin.Capabilities{
      external?: true,
      streaming?: true,
      modes: [:build, :review, :plan],
      resume?: false,
      structured_output?: true
    }
  end

  @impl true
  def discover(opts \\ []) do
    External.discover(__MODULE__, @default_cmd, @min_version, opts)
  end

  @impl true
  def execute(%Brief{} = brief, opts \\ []) do
    External.run(id(), brief, @default_cmd, build_args(brief), &parse_line/2, opts)
  end

  @doc "Builds the argument list for `opencode` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    base = ["run", "--format", "json", "--dir", brief.worktree]
    base = if brief.mode == :build, do: base ++ ["--auto"], else: base

    base =
      case Map.get(brief.config, :model) do
        model when is_binary(model) and byte_size(model) > 0 -> base ++ ["-m", model]
        _ -> base
      end

    base =
      case Map.get(brief.config, :variant) do
        variant when is_binary(variant) and byte_size(variant) > 0 ->
          base ++ ["--variant", variant]

        _ ->
          base
      end

    base =
      case Map.get(brief.config, :agent) do
        agent when is_binary(agent) and byte_size(agent) > 0 -> base ++ ["--agent", agent]
        _ -> base
      end

    base =
      case Map.get(brief.config, :extra_args) do
        extra when is_list(extra) ->
          base ++ Enum.filter(extra, &(is_binary(&1) and byte_size(&1) > 0))

        _ ->
          base
      end

    base ++ [brief.task]
  end

  @doc "Pure parser for one line of `opencode run --format json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "step_start"} = msg} ->
        sid = string_or(msg["sessionID"], state.session_id)
        next = %{state | session_id: sid}
        {next, [Event.new(:status, state.plugin, state.run_id, %{"type" => "step_start"})]}

      {:ok, %{"type" => "text", "part" => %{"text" => text}}} when is_binary(text) ->
        next = External.append_text(state, text)
        {next, [Event.new(:text, state.plugin, state.run_id, %{"text" => text})]}

      {:ok, %{"type" => "tool_use", "part" => %{"tool" => tool} = part}} when is_binary(tool) ->
        tool_state = if is_map(part["state"]), do: part["state"], else: %{}
        tool_time = if is_map(tool_state["time"]), do: tool_state["time"], else: %{}

        duration_ms =
          case {tool_time["start"], tool_time["end"]} do
            {s, e} when is_integer(s) and is_integer(e) and e >= s -> e - s
            _ -> nil
          end

        payload =
          %{
            "id" => part["id"],
            "tool" => tool,
            "status" => tool_state["status"],
            "title" => tool_state["title"],
            "duration_ms" => duration_ms
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        ev = Event.new(:tool_call, state.plugin, state.run_id, payload)
        {state, [ev]}

      {:ok, %{"type" => "step_finish", "part" => %{"reason" => reason} = part}}
      when is_binary(reason) ->
        usage = accumulate_usage(part["tokens"], state.usage)
        next = %{state | usage: usage}

        next =
          if reason == "stop" and state.status != :failed,
            do: %{next | status: :completed},
            else: next

        step_usage = extract_step_usage(part["tokens"], part["cost"])

        events = [
          Event.new(:status, state.plugin, state.run_id, %{"reason" => reason})
          | if(map_size(step_usage) > 0,
              do: [Event.new(:usage, state.plugin, state.run_id, step_usage)],
              else: []
            )
        ]

        {next, events}

      {:ok, %{"type" => "error"} = msg} ->
        message = extract_error_message(msg)
        err = %{"code" => "opencode_error", "message" => message, "retryable" => false}
        next = %{state | status: :failed, error: err}
        {next, [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp extract_error_message(%{"error" => %{"message" => m}}) when is_binary(m) and m != "",
    do: m

  defp extract_error_message(%{"message" => m}) when is_binary(m) and m != "", do: m
  defp extract_error_message(_), do: "opencode execution failed"

  defp accumulate_usage(%{} = tokens, prev) do
    prev_map = if is_map(prev), do: prev, else: %{}
    cache = if is_map(tokens["cache"]), do: tokens["cache"], else: %{}

    %{}
    |> add_int(
      "input_tokens",
      prev_map["input_tokens"],
      tokens["input"] || tokens["input_tokens"]
    )
    |> add_int(
      "output_tokens",
      prev_map["output_tokens"],
      tokens["output"] || tokens["output_tokens"]
    )
    |> add_int(
      "cache_read_tokens",
      prev_map["cache_read_tokens"],
      cache["read"] || tokens["cache_read_tokens"]
    )
    |> add_int(
      "cache_write_tokens",
      prev_map["cache_write_tokens"],
      cache["write"] || tokens["cache_write_tokens"]
    )
    |> case do
      empty when map_size(empty) == 0 -> prev
      map -> map
    end
  end

  defp accumulate_usage(_other, fallback), do: fallback

  defp extract_step_usage(tokens, cost) do
    tokens_map = if is_map(tokens), do: tokens, else: %{}
    cache = if is_map(tokens_map["cache"]), do: tokens_map["cache"], else: %{}

    %{}
    |> put_non_neg_int("input_tokens", tokens_map["input"] || tokens_map["input_tokens"])
    |> put_non_neg_int("output_tokens", tokens_map["output"] || tokens_map["output_tokens"])
    |> put_non_neg_int("reasoning_tokens", tokens_map["reasoning"])
    |> put_non_neg_int("cache_read_tokens", cache["read"] || tokens_map["cache_read_tokens"])
    |> put_non_neg_int("cache_write_tokens", cache["write"] || tokens_map["cache_write_tokens"])
    |> put_non_neg_float("cost_usd", cost)
  end

  defp put_non_neg_int(map, key, val) when is_integer(val) and val >= 0,
    do: Map.put(map, key, val)

  defp put_non_neg_int(map, _key, _val), do: map

  defp put_non_neg_float(map, key, val) when is_number(val) and val >= 0,
    do: Map.put(map, key, val * 1.0)

  defp put_non_neg_float(map, _key, _val), do: map

  defp add_int(map, key, prev, val) when is_integer(val) and val >= 0 do
    base = if is_integer(prev) and prev >= 0, do: prev, else: 0
    Map.put(map, key, base + val)
  end

  defp add_int(map, key, prev, _val) when is_integer(prev) and prev >= 0,
    do: Map.put(map, key, prev)

  defp add_int(map, _key, _prev, _val), do: map

  defp string_or(val, _fallback) when is_binary(val) and byte_size(val) > 0, do: val
  defp string_or(_val, fallback), do: fallback
end
