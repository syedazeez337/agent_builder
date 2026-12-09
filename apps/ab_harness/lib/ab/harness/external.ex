defmodule AB.Harness.External do
  @moduledoc """
  Shared discovery, version checking, process streaming, and recorded-stream
  replay for external CLI harness plugins (Claude Code, Codex, agy).

  Uses `AB.Platform.Executable` and `AB.Process` (no shell strings, no bare
  ports), enforces bounded output and line budgets, and handles protocol drift
  and malformed JSON lines safely without raising or creating atoms (W9).
  """

  alias AB.Data.JSON
  alias AB.Harness.{Brief, Event, Plugin, Result}
  alias AB.Observe.Telemetry
  alias AB.Platform.Executable

  @version_timeout_ms 5_000
  @max_version_lines 32
  @chunk_timeout_ms 30_000
  @max_summary_bytes 4_000
  @max_events 20_000

  @type version :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @type parser_state :: %{
          plugin: String.t(),
          plugin_version: String.t() | nil,
          run_id: String.t(),
          issue_id: String.t() | nil,
          session_id: String.t() | nil,
          status: Result.status() | nil,
          text_chunks: [String.t()],
          text_bytes: non_neg_integer(),
          summary: String.t() | nil,
          usage: map() | nil,
          error: map() | nil,
          malformed_lines: non_neg_integer(),
          events_seen: non_neg_integer()
        }

  @doc """
  Discovers an external CLI plugin executable and checks its `--version` output
  against `min_version`.

  Options:
    * `:executable` - override executable path or name.
    * `:exec_adapter` - `AB.Platform.Executable.Adapter` for deterministic tests.
    * `:version_probe` - custom `(path -> {:ok, output} | {:error, reason})` for tests.
  """
  @spec discover(module(), String.t(), String.t(), keyword()) :: {:ok, Plugin.Info.t()}
  def discover(module, default_cmd, min_version_str, opts \\ []) do
    cmd = Keyword.get(opts, :executable, default_cmd)
    exec_opts = Keyword.take(opts, [:adapter, :env, :path])
    probe = Keyword.get(opts, :version_probe)
    id = module.id()
    caps = module.capabilities()

    info =
      case Executable.resolve(cmd, exec_opts) do
        {:ok, %Executable{path: path}} ->
          check_version(module, id, caps, path, min_version_str, probe)

        {:error, reason} ->
          %Plugin.Info{
            id: id,
            module: module,
            available?: false,
            capabilities: caps,
            min_version: min_version_str,
            reason: {:not_found, reason}
          }
      end

    Telemetry.execute(
      [:ab, :harness, :discover],
      %{count: 1},
      %{plugin: id, available: info.available?}
    )

    {:ok, info}
  end

  @doc "Parses the first `MAJOR.MINOR.PATCH` semver tuple from CLI version output."
  @spec parse_version(term()) :: {:ok, version(), String.t()} | :error
  def parse_version(text) when is_binary(text) do
    case Regex.run(~r/(\d+)\.(\d+)\.(\d+)/, text) do
      [full, maj, min, pat] ->
        {:ok, {String.to_integer(maj), String.to_integer(min), String.to_integer(pat)}, full}

      _ ->
        :error
    end
  end

  def parse_version(_other), do: :error

  @doc "Returns `true` if `actual` semver is greater than or equal to `minimum`."
  @spec version_at_least?(version(), version()) :: boolean()
  def version_at_least?({a1, a2, a3}, {b1, b2, b3}), do: {a1, a2, a3} >= {b1, b2, b3}

  @doc "Initializes a pure stream-parser accumulator for an external plugin run."
  @spec new_state(String.t(), Brief.t(), String.t() | nil) :: parser_state()
  def new_state(plugin_id, %Brief{} = brief, plugin_version \\ nil) do
    %{
      plugin: plugin_id,
      plugin_version: plugin_version,
      run_id: brief.id,
      issue_id: brief.issue_id,
      session_id: nil,
      status: nil,
      text_chunks: [],
      text_bytes: 0,
      summary: nil,
      usage: nil,
      error: nil,
      malformed_lines: 0,
      events_seen: 0
    }
  end

  @doc """
  Replays a recorded list of output lines plus an exit code through `parser_fun`
  and returns a schema-valid `AB.Harness.Result.t()`.
  """
  @spec replay(
          String.t(),
          Brief.t(),
          [String.t()],
          (String.t(), parser_state() -> {parser_state(), [Event.t()]}),
          keyword()
        ) :: {:ok, Result.t()} | {:error, term()}
  def replay(plugin_id, %Brief{} = brief, lines, parser_fun, opts \\ [])
      when is_list(lines) and is_function(parser_fun, 2) do
    exit_code = Keyword.get(opts, :exit_code, 0)
    plugin_version = Keyword.get(opts, :plugin_version)
    state = new_state(plugin_id, brief, plugin_version)

    final_state =
      Enum.reduce(lines, state, fn line, acc ->
        process_line(line, acc, brief.on_event, parser_fun)
      end)

    finalize(final_state, exit_code)
  end

  @doc """
  Runs an external CLI plugin via `AB.Process` (or replays `:recorded_stream`
  in opts for CI/testing) and returns a schema-valid `AB.Harness.Result.t()`.
  """
  @spec run(
          String.t(),
          Brief.t(),
          String.t(),
          [String.t()],
          (String.t(), parser_state() -> {parser_state(), [Event.t()]}),
          keyword()
        ) :: {:ok, Result.t()} | {:error, term()}
  def run(plugin_id, %Brief{} = brief, cmd, args, parser_fun, opts \\ []) do
    case Keyword.fetch(opts, :recorded_stream) do
      {:ok, lines} when is_list(lines) ->
        replay(plugin_id, brief, lines, parser_fun, opts)

      :error ->
        run_live(plugin_id, brief, cmd, args, parser_fun, opts)
    end
  end

  @doc "Appends bounded assistant text into the parser state."
  @spec append_text(parser_state(), String.t()) :: parser_state()
  def append_text(state, text) when is_binary(text) and byte_size(text) > 0 do
    if String.valid?(text) and state.text_bytes < @max_summary_bytes do
      remaining = @max_summary_bytes - state.text_bytes
      slice = String.slice(text, 0, remaining)

      %{
        state
        | text_chunks: [slice | state.text_chunks],
          text_bytes: state.text_bytes + byte_size(slice)
      }
    else
      state
    end
  end

  def append_text(state, _other), do: state

  @doc "Safely decodes one JSON object line with strict depth/node/byte limits."
  @spec decode_json_line(String.t()) :: {:ok, map()} | :error
  def decode_json_line(line) when is_binary(line) do
    trimmed = String.trim(line)

    if trimmed == "" do
      :error
    else
      case JSON.decode_object(trimmed, max_bytes: 256 * 1024, max_depth: 32, max_nodes: 5_000) do
        {:ok, map} -> {:ok, map}
        {:error, _} -> :error
      end
    end
  end

  def decode_json_line(_other), do: :error

  @doc "Finalizes parser state and exit code into a schema-valid `AB.Harness.Result.t()`."
  @spec finalize(parser_state(), integer() | nil) :: {:ok, Result.t()} | {:error, term()}
  def finalize(state, exit_code) do
    accumulated =
      state.text_chunks
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> String.trim()

    summary =
      cond do
        is_binary(state.summary) and String.trim(state.summary) != "" -> state.summary
        accumulated != "" -> accumulated
        true -> nil
      end

    {status, error} = resolve_terminal(state.status, state.error, exit_code, summary)

    Result.build(%{
      plugin: state.plugin,
      plugin_version: state.plugin_version,
      status: status,
      session_id: state.session_id,
      exit_code: exit_code,
      summary: summary,
      usage: state.usage,
      error: error,
      run_id: state.run_id,
      issue_id: state.issue_id,
      metadata: %{
        "malformed_lines" => state.malformed_lines,
        "events_seen" => state.events_seen
      }
    })
  end

  defp resolve_terminal(explicit, error, exit_code, _summary)
       when explicit in [:completed, :failed, :blocked, :cancelled, :unknown] do
    cond do
      explicit == :completed and is_integer(exit_code) and exit_code != 0 ->
        {:failed,
         error ||
           %{
             "code" => "nonzero_exit",
             "message" => "plugin exited with status #{exit_code}",
             "retryable" => false
           }}

      true ->
        {explicit, error}
    end
  end

  defp resolve_terminal(nil, error, 0, summary) when is_binary(summary) and summary != "" do
    {:completed, error}
  end

  defp resolve_terminal(nil, error, 0, _summary) do
    {:unknown,
     error ||
       %{
         "code" => "missing_terminal_result",
         "message" => "plugin exited 0 without a terminal result or summary",
         "retryable" => false
       }}
  end

  defp resolve_terminal(nil, error, exit_code, _summary) when is_integer(exit_code) do
    {:failed,
     error ||
       %{
         "code" => "nonzero_exit",
         "message" => "plugin exited with status #{exit_code}",
         "retryable" => false
       }}
  end

  defp resolve_terminal(nil, error, nil, _summary) do
    {:unknown,
     error ||
       %{
         "code" => "stream_interrupted",
         "message" => "plugin stream ended without an exit status",
         "retryable" => false
       }}
  end

  defp run_live(plugin_id, brief, cmd, args, parser_fun, opts) do
    exec_opts = Keyword.take(opts, [:adapter, :path, :pathext])
    stdin = Keyword.get(opts, :stdin, "")
    plugin_version = Keyword.get(opts, :plugin_version)

    with {:ok, %Executable{} = resolved} <- Executable.resolve(cmd, exec_opts),
         {:ok, launch} <-
           Executable.prepare(resolved, args, stdin, Keyword.take(opts, [:adapter])),
         {:ok, job} <-
           AB.Process.start(launch,
             timeout: brief.timeout_ms,
             format: :lines,
             stdin: :close,
             cwd: brief.worktree
           ) do
      emit_event(brief.on_event, Event.new(:started, plugin_id, brief.id))
      state = new_state(plugin_id, brief, plugin_version)
      deadline_ms = System.monotonic_time(:millisecond) + brief.timeout_ms
      chunk_timeout_ms = min(Keyword.get(opts, :chunk_timeout_ms, @chunk_timeout_ms), 60_000)

      try do
        drain_process(job, state, brief, parser_fun, deadline_ms, chunk_timeout_ms)
      after
        _ = AB.Process.cancel(job)
      end
    else
      {:error, reason} ->
        Result.build(%{
          plugin: plugin_id,
          plugin_version: plugin_version,
          status: :failed,
          run_id: brief.id,
          issue_id: brief.issue_id,
          summary: "failed to start external plugin",
          error: %{
            "code" => "launch_failed",
            "message" => "could not start #{plugin_id}: #{inspect(reason)}",
            "retryable" => false
          }
        })
    end
  end

  defp drain_process(job, state, brief, parser_fun, deadline_ms, chunk_timeout_ms) do
    remaining = max(deadline_ms - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      state = %{
        state
        | status: :unknown,
          error: %{
            "code" => "timeout",
            "message" => "external plugin exceeded deadline",
            "retryable" => false
          }
      }

      finalize(state, nil)
    else
      wait_ms = min(remaining, chunk_timeout_ms)

      case AB.Process.next(job, wait_ms) do
        {:ok, {:line, line}} ->
          next_state = process_line(line, state, brief.on_event, parser_fun)
          drain_process(job, next_state, brief, parser_fun, deadline_ms, chunk_timeout_ms)

        {:ok, {:exit, code}} ->
          finalize(state, code)

        {:error, :eof} ->
          finalize(state, nil)

        {:error, reason} when reason in [:receive_timeout, :timeout] ->
          drain_process(job, state, brief, parser_fun, deadline_ms, chunk_timeout_ms)

        {:error, reason} ->
          state = %{
            state
            | status: :unknown,
              error: %{
                "code" => "process_stream_error",
                "message" => "process stream failed: #{inspect(reason)}",
                "retryable" => false
              }
          }

          finalize(state, nil)
      end
    end
  end

  defp process_line(line, state, on_event, parser_fun) do
    if state.events_seen >= @max_events do
      state
    else
      {next_state, events} =
        try do
          parser_fun.(line, state)
        rescue
          _ -> {%{state | malformed_lines: state.malformed_lines + 1}, []}
        end

      Enum.each(events, &emit_event(on_event, &1))
      %{next_state | events_seen: next_state.events_seen + 1}
    end
  end

  defp emit_event(fun, %Event{} = event) do
    Telemetry.execute(
      [:ab, :harness, :event],
      %{count: 1},
      %{
        plugin: event.plugin,
        run_id: event.run_id,
        type: event.type,
        payload: sanitize_event_payload(event)
      }
    )

    if is_function(fun, 1) do
      try do
        fun.(event)
        :ok
      rescue
        _ -> :ok
      end
    else
      :ok
    end
  end

  defp emit_event(_, _), do: :ok

  defp sanitize_event_payload(%Event{type: :text, payload: %{"text" => text}})
       when is_binary(text) do
    %{"bytes" => byte_size(text)}
  end

  defp sanitize_event_payload(%Event{payload: payload}) when is_map(payload) do
    Map.take(payload, [
      "type",
      "reason",
      "tool",
      "status",
      "duration_ms",
      "input_tokens",
      "output_tokens",
      "reasoning_tokens",
      "cache_read_tokens",
      "cache_write_tokens",
      "cost_usd",
      "message"
    ])
  end

  defp sanitize_event_payload(_), do: %{}

  defp check_version(module, id, caps, path, min_version_str, probe) do
    probe_result =
      if is_function(probe, 1) do
        probe.(path)
      else
        run_version_probe(path)
      end

    with {:ok, raw_output} <- probe_result,
         {:ok, actual, actual_str} <- parse_version(raw_output),
         {:ok, min_v, _} <- parse_version(min_version_str) do
      if version_at_least?(actual, min_v) do
        %Plugin.Info{
          id: id,
          module: module,
          available?: true,
          capabilities: caps,
          executable: path,
          version: actual_str,
          min_version: min_version_str
        }
      else
        %Plugin.Info{
          id: id,
          module: module,
          available?: false,
          capabilities: caps,
          executable: path,
          version: actual_str,
          min_version: min_version_str,
          reason: {:unsupported_version, actual_str, min_version_str}
        }
      end
    else
      :error ->
        %Plugin.Info{
          id: id,
          module: module,
          available?: false,
          capabilities: caps,
          executable: path,
          min_version: min_version_str,
          reason: :unparseable_version
        }

      {:error, reason} ->
        %Plugin.Info{
          id: id,
          module: module,
          available?: false,
          capabilities: caps,
          executable: path,
          min_version: min_version_str,
          reason: {:version_probe_failed, reason}
        }
    end
  end

  defp run_version_probe(path) do
    with {:ok, %Executable{} = resolved} <- Executable.resolve(path),
         {:ok, launch} <- Executable.prepare(resolved, ["--version"], "", []),
         {:ok, job} <-
           AB.Process.start(launch, timeout: @version_timeout_ms, format: :lines, stdin: :close) do
      try do
        collect_version_lines(job, [], 0)
      after
        _ = AB.Process.cancel(job)
      end
    end
  end

  defp collect_version_lines(_job, acc, count) when count >= @max_version_lines do
    {:ok, acc |> Enum.reverse() |> Enum.join("\n")}
  end

  defp collect_version_lines(job, acc, count) do
    case AB.Process.next(job, @version_timeout_ms) do
      {:ok, {:line, line}} -> collect_version_lines(job, [line | acc], count + 1)
      {:ok, {:exit, 0}} -> {:ok, acc |> Enum.reverse() |> Enum.join("\n")}
      {:ok, {:exit, code}} -> {:error, {:exit_status, code}}
      {:error, reason} -> {:error, reason}
    end
  end
end
