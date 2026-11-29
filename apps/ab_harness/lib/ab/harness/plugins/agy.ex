defmodule AB.Harness.Plugins.Agy do
  @moduledoc """
  Optional external worker-engine plugin for Antigravity CLI (`agy`).

  Runs `agy -p <task> --output-format stream-json` via `AB.Process` and parses
  its JSONL stream into normalized `AB.Harness.Event`s and a schema-valid
  `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "agy"
  @min_version "0.1.0"

  @impl true
  def id, do: "agy"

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
      # launches until rung 2 cwd support lands so agy never edits the wrong
      # worktree.
      AB.Harness.Result.build(%{
        plugin: id(),
        status: :failed,
        run_id: brief.id,
        issue_id: brief.issue_id,
        summary: "live agy execution requires AB.Process cwd support",
        error: %{
          "code" => "cwd_not_supported",
          "message" => "live agy launch refused until AB.Process supports :cwd",
          "retryable" => false
        }
      })
    end
  end

  @doc "Builds the argument list for `agy` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    base = ["-p", brief.task, "--output-format", "stream-json"]

    base =
      case brief.mode do
        :review -> base ++ ["--mode", "plan"]
        :plan -> base ++ ["--mode", "plan"]
        :build -> base
      end

    case Map.get(brief.config, :model) do
      model when is_binary(model) and byte_size(model) > 0 -> base ++ ["--model", model]
      _ -> base
    end
  end

  @doc "Pure parser for one line of `agy` `stream-json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "init"} = msg} ->
        session_id = string_or(msg["session_id"] || msg["conversation_id"], state.session_id)
        next = %{state | session_id: session_id}
        {next, [Event.new(:status, state.plugin, state.run_id, %{"session_id" => session_id})]}

      {:ok, %{"type" => "message", "text" => text}} when is_binary(text) ->
        next = External.append_text(state, text)
        {next, [Event.new(:text, state.plugin, state.run_id, %{"text" => text})]}

      {:ok, %{"type" => "tool_use", "name" => name} = msg} when is_binary(name) ->
        ev =
          Event.new(:tool_call, state.plugin, state.run_id, %{
            "id" => msg["id"],
            "tool" => name
          })

        {state, [ev]}

      {:ok, %{"type" => "result"} = msg} ->
        parse_result(msg, state)

      {:ok, %{"type" => "error"} = msg} ->
        message = string_or(msg["message"], "agy execution failed")
        err = %{"code" => "agy_error", "message" => message, "retryable" => false}
        next = %{state | status: :failed, error: err}
        {next, [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp parse_result(msg, state) do
    session_id = string_or(msg["session_id"] || msg["conversation_id"], state.session_id)
    summary = string_or(msg["summary"] || msg["result"], state.summary)
    usage = if is_map(msg["usage"]), do: msg["usage"], else: state.usage

    {status, error} =
      case msg["status"] do
        "completed" ->
          {:completed, nil}

        "blocked" ->
          {:blocked, nil}

        "cancelled" ->
          {:cancelled, nil}

        "unknown" ->
          {:unknown, nil}

        "failed" ->
          {:failed,
           %{"code" => "agy_failed", "message" => summary || "agy failed", "retryable" => false}}

        nil ->
          {:completed, nil}

        other ->
          {:unknown,
           %{
             "code" => "unknown_status",
             "message" => "unknown status: #{inspect(other)}",
             "retryable" => false
           }}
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

  defp string_or(val, _fallback) when is_binary(val) and byte_size(val) > 0, do: val
  defp string_or(_other, fallback), do: fallback
end
