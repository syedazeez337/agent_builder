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
        ev =
          Event.new(:tool_call, state.plugin, state.run_id, %{
            "id" => part["id"],
            "tool" => tool
          })

        {state, [ev]}

      {:ok, %{"type" => "step_finish", "part" => %{"reason" => reason} = part}}
      when is_binary(reason) ->
        usage = accumulate_usage(part["tokens"], state.usage)
        next = %{state | usage: usage}

        next =
          if reason == "stop" and state.status != :failed,
            do: %{next | status: :completed},
            else: next

        {next, [Event.new(:status, state.plugin, state.run_id, %{"reason" => reason})]}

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
    |> case do
      empty when map_size(empty) == 0 -> prev
      map -> map
    end
  end

  defp accumulate_usage(_other, fallback), do: fallback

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
