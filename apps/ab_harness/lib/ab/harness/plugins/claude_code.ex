defmodule AB.Harness.Plugins.ClaudeCode do
  @moduledoc """
  Optional external worker-engine plugin for Claude Code (`claude`).

  Runs `claude --print --output-format stream-json --verbose` via `AB.Process`
  and parses its JSONL stream into normalized `AB.Harness.Event`s and a
  schema-valid `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "claude"
  @min_version "1.0.0"

  @impl true
  def id, do: "claude_code"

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
    if Keyword.has_key?(opts, :recorded_stream) do
      External.run(id(), brief, @default_cmd, build_args(brief), &parse_line/2, opts)
    else
      # AB.Process does not yet accept a working directory (`cwd`); refuse live
      # launches until rung 2 cwd support lands so Claude Code never edits the
      # wrong worktree.
      AB.Harness.Result.build(%{
        plugin: id(),
        status: :failed,
        run_id: brief.id,
        issue_id: brief.issue_id,
        summary: "live claude_code execution requires AB.Process cwd support",
        error: %{
          "code" => "cwd_not_supported",
          "message" => "live claude_code launch refused until AB.Process supports :cwd",
          "retryable" => false
        }
      })
    end
  end

  @doc "Builds the argument list for `claude` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    base = ["--print", "--output-format", "stream-json", "--verbose"]

    base =
      case Map.get(brief.config, :model) do
        model when is_binary(model) and byte_size(model) > 0 -> base ++ ["--model", model]
        _ -> base
      end

    perm_mode =
      case Map.get(brief.config, :permission_mode) do
        mode when is_binary(mode) and byte_size(mode) > 0 -> mode
        _ when brief.mode in [:review, :plan] -> "plan"
        _ -> nil
      end

    base = if perm_mode, do: base ++ ["--permission-mode", perm_mode], else: base
    base ++ [brief.task]
  end

  @doc "Pure parser for one line of Claude Code `stream-json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "system"} = msg} ->
        session_id = string_or(msg["session_id"], state.session_id)
        next = %{state | session_id: session_id}
        {next, [Event.new(:status, state.plugin, state.run_id, %{"subtype" => msg["subtype"]})]}

      {:ok, %{"type" => "assistant", "message" => %{"content" => blocks}}} when is_list(blocks) ->
        parse_content_blocks(blocks, state, [])

      {:ok, %{"type" => "result"} = msg} ->
        parse_result(msg, state)

      {:ok, %{"type" => "error"} = msg} ->
        message = extract_error_message(msg)
        err = %{"code" => "claude_error", "message" => message, "retryable" => false}
        next = %{state | status: :failed, error: err}
        {next, [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp parse_content_blocks([], state, rev_events), do: {state, Enum.reverse(rev_events)}

  defp parse_content_blocks([%{"type" => "text", "text" => text} | rest], state, acc)
       when is_binary(text) do
    next = External.append_text(state, text)
    ev = Event.new(:text, state.plugin, state.run_id, %{"text" => text})
    parse_content_blocks(rest, next, [ev | acc])
  end

  defp parse_content_blocks([%{"type" => "tool_use", "name" => name} = block | rest], state, acc)
       when is_binary(name) do
    ev =
      Event.new(:tool_call, state.plugin, state.run_id, %{
        "id" => block["id"],
        "tool" => name
      })

    parse_content_blocks(rest, state, [ev | acc])
  end

  defp parse_content_blocks([_other | rest], state, acc) do
    parse_content_blocks(rest, state, acc)
  end

  defp parse_result(msg, state) do
    session_id = string_or(msg["session_id"], state.session_id)
    summary = string_or(msg["result"], state.summary)
    usage = extract_usage(msg)
    is_error = msg["is_error"] == true or msg["subtype"] not in [nil, "success"]

    {status, error} =
      if is_error do
        {:failed,
         %{
           "code" => string_or(msg["subtype"], "claude_failed"),
           "message" => string_or(msg["result"], "claude execution failed"),
           "retryable" => false
         }}
      else
        {:completed, nil}
      end

    next = %{
      state
      | session_id: session_id,
        status: status,
        summary: summary,
        usage: usage,
        error: error
    }

    {next, [Event.new(:completed, state.plugin, state.run_id, %{"status" => status})]}
  end

  defp extract_usage(msg) do
    raw = if is_map(msg["usage"]), do: msg["usage"], else: %{}

    %{
      "input_tokens" => raw["input_tokens"],
      "output_tokens" => raw["output_tokens"],
      "cache_read_tokens" => raw["cache_read_input_tokens"],
      "cache_write_tokens" => raw["cache_creation_input_tokens"],
      "duration_ms" => msg["duration_ms"]
    }
  end

  defp extract_error_message(%{"error" => %{"message" => m}}) when is_binary(m) and m != "", do: m
  defp extract_error_message(%{"message" => m}) when is_binary(m) and m != "", do: m
  defp extract_error_message(_), do: "claude error"

  defp string_or(val, _fallback) when is_binary(val) and byte_size(val) > 0, do: val
  defp string_or(_other, fallback), do: fallback
end
