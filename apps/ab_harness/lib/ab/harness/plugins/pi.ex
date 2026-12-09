defmodule AB.Harness.Plugins.Pi do
  @moduledoc """
  Optional external worker-engine plugin for Pi (`https://pi.dev/`,
  `@earendil-works/pi-coding-agent`).

  Runs `pi --mode json --no-session --no-extensions --no-skills [--model <model>] -p <task>`
  via `AB.Process` (no shell strings) and parses its JSONL event stream into
  normalized `AB.Harness.Event`s and a schema-valid `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "pi"
  @min_version "1.0.0"

  @impl true
  def id, do: "pi"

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

  @doc "Builds the argument list for `pi` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    base = ["--mode", "json", "--no-session", "--no-extensions", "--no-skills"]

    base =
      case Map.get(brief.config, :model) do
        model when is_binary(model) and byte_size(model) > 0 -> base ++ ["--model", model]
        _ -> base
      end

    base =
      case Map.get(brief.config, :extra_args) do
        extra when is_list(extra) ->
          base ++ Enum.filter(extra, &(is_binary(&1) and byte_size(&1) > 0))

        _ ->
          base
      end

    base ++ ["-p", brief.task]
  end

  @doc "Pure parser for one line of `pi --mode json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "session"} = msg} ->
        sid = string_or(msg["id"], state.session_id)
        {%{state | session_id: sid}, []}

      {:ok, %{"type" => "turn_start"}} ->
        {state, [Event.new(:status, state.plugin, state.run_id, %{"type" => "step_start"})]}

      {:ok, %{"type" => "tool_execution_end"} = msg} ->
        tool = msg["toolName"] || "unknown"
        status = if msg["isError"] == true, do: "error", else: "completed"

        payload =
          %{
            "id" => msg["toolCallId"],
            "tool" => tool,
            "status" => status,
            "duration_ms" => msg["durationMs"]
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        {state, [Event.new(:tool_call, state.plugin, state.run_id, payload)]}

      {:ok, %{"type" => "message_end", "message" => %{"role" => "assistant"} = msg}} ->
        text = extract_assistant_text(msg["content"])
        next = if text != "", do: External.append_text(state, text), else: state
        usage = accumulate_usage(msg["usage"], next.usage)
        next = %{next | usage: usage}

        step_usage = extract_step_usage(msg["usage"])

        events =
          []
          |> maybe_prepend(
            text != "",
            Event.new(:text, state.plugin, state.run_id, %{"text" => text})
          )
          |> maybe_prepend(
            map_size(step_usage) > 0,
            Event.new(:usage, state.plugin, state.run_id, step_usage)
          )

        next =
          if msg["stopReason"] == "error" and is_binary(msg["errorMessage"]) do
            err = %{
              "code" => "pi_error",
              "message" => msg["errorMessage"],
              "retryable" => false
            }

            %{next | status: :failed, error: err}
          else
            next
          end

        {next, Enum.reverse(events)}

      {:ok, %{"type" => "agent_end"} = msg} ->
        will_retry = msg["willRetry"] == true

        next =
          if not will_retry and state.status != :failed do
            %{state | status: :completed}
          else
            state
          end

        {next, [Event.new(:status, state.plugin, state.run_id, %{"reason" => "agent_end"})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp extract_assistant_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text" and is_binary(&1["text"])))
    |> Enum.map_join("\n", & &1["text"])
  end

  defp extract_assistant_text(_), do: ""

  defp accumulate_usage(%{} = usage, prev) do
    prev_map = if is_map(prev), do: prev, else: %{}

    %{}
    |> add_int("input_tokens", prev_map["input_tokens"], usage["input"])
    |> add_int("output_tokens", prev_map["output_tokens"], usage["output"])
    |> add_int("cache_read_tokens", prev_map["cache_read_tokens"], usage["cacheRead"])
    |> add_int("cache_write_tokens", prev_map["cache_write_tokens"], usage["cacheWrite"])
    |> case do
      empty when map_size(empty) == 0 -> prev
      map -> map
    end
  end

  defp accumulate_usage(_, fallback), do: fallback

  defp extract_step_usage(%{} = usage) do
    cost_total =
      case usage["cost"] do
        %{"total" => c} when is_number(c) and c >= 0 -> c * 1.0
        _ -> nil
      end

    %{}
    |> put_non_neg_int("input_tokens", usage["input"])
    |> put_non_neg_int("output_tokens", usage["output"])
    |> put_non_neg_int("reasoning_tokens", usage["reasoning"])
    |> put_non_neg_int("cache_read_tokens", usage["cacheRead"])
    |> put_non_neg_int("cache_write_tokens", usage["cacheWrite"])
    |> put_non_neg_float("cost_usd", cost_total)
  end

  defp extract_step_usage(_), do: %{}

  defp add_int(map, key, prev, val) when is_integer(val) and val >= 0 do
    base = if is_integer(prev) and prev >= 0, do: prev, else: 0
    Map.put(map, key, base + val)
  end

  defp add_int(map, key, prev, _val) when is_integer(prev) and prev >= 0,
    do: Map.put(map, key, prev)

  defp add_int(map, _key, _prev, _val), do: map

  defp put_non_neg_int(map, key, val) when is_integer(val) and val >= 0,
    do: Map.put(map, key, val)

  defp put_non_neg_int(map, _key, _val), do: map

  defp put_non_neg_float(map, key, val) when is_number(val) and val >= 0,
    do: Map.put(map, key, val * 1.0)

  defp put_non_neg_float(map, _key, _val), do: map

  defp maybe_prepend(list, true, item), do: [item | list]
  defp maybe_prepend(list, false, _item), do: list

  defp string_or(val, _fallback) when is_binary(val) and byte_size(val) > 0, do: val
  defp string_or(_val, fallback), do: fallback
end
