defmodule AB.Harness.Plugins.Codex do
  @moduledoc """
  Optional external worker-engine plugin for Codex CLI (`codex`).

  Runs `codex exec --json -C <worktree> <task>` via `AB.Process` and parses
  its JSONL event stream into normalized `AB.Harness.Event`s and a schema-valid
  `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "codex"
  @min_version "0.1.0"

  @impl true
  def id, do: "codex"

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
    cmd = Keyword.get(opts, :executable, Map.get(brief.config, :executable, @default_cmd))
    args = build_args(brief)
    External.run(id(), brief, cmd, args, &parse_line/2, opts)
  end

  @doc "Builds the argument list for `codex exec` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    base = ["exec", "--json", "-C", brief.worktree]

    base =
      case Map.get(brief.config, :model) do
        model when is_binary(model) and byte_size(model) > 0 -> base ++ ["-m", model]
        _ -> base
      end

    base =
      case brief.mode do
        :review -> base ++ ["-s", "read-only"]
        :plan -> base ++ ["-s", "read-only"]
        :build -> base
      end

    base ++ [brief.task]
  end

  @doc "Pure parser for one line of Codex `exec --json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "thread.started", "thread_id" => thread_id}} when is_binary(thread_id) ->
        next = %{state | session_id: thread_id}
        {next, [Event.new(:status, state.plugin, state.run_id, %{"thread_id" => thread_id})]}

      {:ok, %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => text}}}
      when is_binary(text) ->
        next = External.append_text(state, text)
        {next, [Event.new(:text, state.plugin, state.run_id, %{"text" => text})]}

      {:ok, %{"type" => "item.completed", "item" => %{"type" => "command_execution"} = item}} ->
        ev =
          Event.new(:tool_result, state.plugin, state.run_id, %{
            "command" => item["command"],
            "exit_code" => item["exit_code"]
          })

        {state, [ev]}

      {:ok, %{"type" => "turn.completed"} = msg} ->
        usage = extract_usage(msg["usage"])
        next = %{state | status: :completed, usage: usage || state.usage}
        {next, [Event.new(:completed, state.plugin, state.run_id, %{"status" => :completed})]}

      {:ok, %{"type" => "turn.failed"} = msg} ->
        message = extract_error_message(msg)
        err = %{"code" => "codex_turn_failed", "message" => message, "retryable" => false}
        next = %{state | status: :failed, error: err}
        {next, [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, %{"type" => "error"} = msg} ->
        message = extract_error_message(msg)
        err = %{"code" => "codex_error", "message" => message, "retryable" => false}
        next = %{state | status: :failed, error: err}
        {next, [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp extract_usage(raw) when is_map(raw) do
    %{
      "input_tokens" => raw["input_tokens"],
      "output_tokens" => raw["output_tokens"],
      "cache_read_tokens" => raw["cached_input_tokens"]
    }
  end

  defp extract_usage(_), do: nil

  defp extract_error_message(%{"error" => %{"message" => m}}) when is_binary(m) and m != "", do: m
  defp extract_error_message(%{"message" => m}) when is_binary(m) and m != "", do: m
  defp extract_error_message(_), do: "codex execution failed"
end
