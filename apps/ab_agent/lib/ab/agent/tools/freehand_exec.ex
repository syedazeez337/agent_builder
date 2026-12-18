defmodule AB.Agent.Tools.FreehandExec do
  @moduledoc """
  Cross-platform first-class shell tool (`bash`) powered by `AB.Tools.Elish`.

  Supports three selectable backends via `context.metadata[:shell_backend]` (or
  application env `:ab_agent, :shell_backend`):

    * `:elish` (default, first-class across Windows, macOS, and Linux): runs
      directly in-process through `AB.Tools.Elish.run/4` (pure-BEAM builtins and
      pipelines -> direct OTP `Port.open` -> persistent `AB.Tools.PwshSession`
      on Windows or `bash`/`sh` on Unix).
    * `:elish_mcp` (MCP option): routes commands over stdio MCP to the `"elish"`
      server attached to `context.metadata[:mcp_bridge]` (falling back cleanly to
      in-process `:elish` if no bridge is attached).
    * `:fastsh` (optional external binary when requested): routes commands over
      stdio MCP to the `"fastsh"` server attached to `context.metadata[:mcp_bridge]`
      (falling back cleanly to in-process `:elish` if `fastsh` is unavailable).
  """

  @behaviour AB.Tools.Tool

  alias AB.Agent.MCPBridge
  alias AB.Tools.{AsyncJob, Context, Elish, Redact}

  @default_timeout_s 120
  @default_test_timeout_s 25
  @max_timeout_s 86_400
  @max_output_bytes 65_536
  @test_runner_re ~r/(?:^|[;&|]\s*|\s)(?:pytest|py\.test|python3?\s+-m\s+(?:pytest|unittest)|mix\s+test|cargo\s+test|go\s+test|npm\s+test|pnpm\s+test|yarn\s+test|jest|vitest|rspec|phpunit)(?:\s|$)/i

  @type backend :: :elish | :elish_mcp | :fastsh

  @doc "Returns the registered tool name (`\"bash\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "bash"

  @doc "Returns the model-facing description of the FreeHand command tool."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Run a command in the worktree (powered by elish across Windows, macOS, and Linux). " <>
      "Returns combined stdout+stderr and exit_code. Pass timeout_s (1-86400) to override the 120s default. " <>
      "For long downloads, builds, or training runs, pass background: true to receive a job_id and continue working, " <>
      "then pass job_id with job_action (status, wait, kill) and optional wait_pattern (regex) to wake immediately on matching output."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `bash`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "command" => %{"type" => "string", "minLength" => 1, "maxLength" => 65_536},
        "timeout_s" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_timeout_s},
        "description" => %{"type" => "string", "maxLength" => 512},
        "background" => %{"type" => "boolean"},
        "job_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "job_action" => %{"type" => "string", "enum" => ["status", "wait", "kill"]},
        "wait_s" => %{"type" => "integer", "minimum" => 1, "maximum" => 300},
        "wait_pattern" => %{"type" => "string", "minLength" => 1, "maxLength" => 256}
      }
    }
  end

  @doc "Returns `:shell` effect class."
  @spec effect_class() :: :shell
  @impl AB.Tools.Tool
  def effect_class, do: :shell

  @doc "Returns `[]` (execution is always scoped to `context.worktree`)."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: []

  @doc "Returns `true` so `AB.Tools.dispatch/4` wraps output in `AB.Tools.Untrusted`."
  @spec untrusted_output?() :: boolean()
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Returns the active shell backend for `context` (`:elish`, `:elish_mcp`, or `:fastsh`)."
  @spec backend(Context.t()) :: backend()
  def backend(%Context{metadata: metadata}) when is_map(metadata) do
    case Map.get(metadata, :shell_backend) || Map.get(metadata, "shell_backend") ||
           Application.get_env(:ab_agent, :shell_backend, :elish) do
      b when b in [:elish, :elish_mcp, :fastsh] -> b
      "elish" -> :elish
      "elish_mcp" -> :elish_mcp
      "fastsh" -> :fastsh
      _ -> :elish
    end
  end

  @doc "Executes `command` in `context.worktree` using the selected backend (first-class `:elish` by default)."
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(%{"command" => _, "job_id" => _}, _context, _deadline) do
    {:error, :ambiguous_command_and_job_id}
  end

  def call(%{"job_id" => job_id} = input, %Context{} = context, deadline)
      when is_binary(job_id) do
    case Map.get(input, "job_action", "wait") do
      "status" ->
        AsyncJob.status(job_id, context.run_id)

      "kill" ->
        AsyncJob.kill_job(job_id, context.run_id)

      _ ->
        requested_ms = Map.get(input, "wait_s", 30) * 1_000

        clamped_ms =
          if is_integer(deadline) do
            remaining = max(deadline - System.monotonic_time(:millisecond) - 1_000, 500)
            min(requested_ms, remaining)
          else
            requested_ms
          end

        wait_opts =
          case Map.get(input, "wait_pattern") do
            pat when is_binary(pat) and pat != "" -> [pattern: pat]
            _ -> []
          end

        AsyncJob.await(job_id, clamped_ms, context.run_id, wait_opts)
    end
  end

  def call(%{"command" => command, "background" => true} = input, %Context{} = context, deadline)
      when is_binary(command) do
    timeout_ms = Map.get(input, "timeout_s", @default_timeout_s) * 1_000

    with {:ok, job_id} <-
           AsyncJob.start_job(command, context.worktree, context,
             timeout_ms: timeout_ms,
             deadline: deadline,
             max_output_bytes: @max_output_bytes,
             session_key:
               {:bg, context.worktree, context.actor, System.unique_integer([:positive])}
           ) do
      {:ok, %{"job_id" => job_id, "status" => "running", "cwd" => context.worktree}}
    end
  end

  def call(%{"command" => command} = input, %Context{} = context, deadline)
      when is_binary(command) do
    explicit_timeout? = Map.has_key?(input, "timeout_s")
    test_runner? = not explicit_timeout? and exploratory_test_command?(command)

    timeout_s =
      cond do
        explicit_timeout? -> Map.get(input, "timeout_s")
        test_runner? -> @default_test_timeout_s
        true -> @default_timeout_s
      end

    timeout_ms = timeout_s * 1_000

    result =
      case {backend(context), mcp_bridge(context)} do
        {:elish_mcp, bridge} when not is_nil(bridge) ->
          call_via_mcp(bridge, "elish", command, timeout_ms, context, deadline)

        {:fastsh, bridge} when not is_nil(bridge) ->
          call_via_mcp(bridge, "fastsh", command, timeout_ms, context, deadline)

        _ ->
          call_in_process_elish(command, timeout_ms, context, deadline)
      end

    case result do
      {:error, %{"error" => "command_timeout"} = err} when test_runner? ->
        hint =
          "\n[verification_timeout: exploratory test command timed out after #{timeout_s}s. " <>
            "Run a focused test file or filter (e.g. -k / -m 'not remote'), or pass timeout_s explicitly if a full suite is required.]"

        {:error, Map.update(err, "output", hint, &(&1 <> hint))}

      other ->
        other
    end
  end

  def call(_input, _context, _deadline), do: {:error, :missing_command_or_job_id}

  defp exploratory_test_command?(command) do
    Regex.match?(@test_runner_re, command) and
      not Regex.match?(~r/(?:^|[;&|]\s*|\s)timeout\s+\d+/, command)
  end

  defp call_in_process_elish(command, timeout_ms, %Context{} = context, deadline) do
    case Elish.run(command, context.worktree, context,
           timeout_ms: timeout_ms,
           deadline: deadline,
           max_output_bytes: @max_output_bytes,
           session_key: {context.worktree, context.actor}
         ) do
      {:ok, res} ->
        {:ok, Map.delete(res, "tier")}

      {:error, _} = err ->
        err
    end
  end

  defp call_via_mcp(bridge, server_name, command, timeout_ms, %Context{} = context, deadline) do
    cond do
      String.contains?(command, <<0>>) ->
        {:error, :invalid_argv}

      Redact.redact_string(command, context) != command ->
        {:error, :credential_in_input}

      true ->
        args = %{
          "cmd" => command,
          "cwd" => context.worktree,
          "timeout_ms" => timeout_ms,
          "max_output_bytes" => @max_output_bytes
        }

        case MCPBridge.call_tool(bridge, server_name, "run", args, context, deadline) do
          {:ok, %{"is_error" => true, "content" => text}} ->
            {:ok,
             %{
               "exit_code" => 1,
               "output" => text,
               "truncated" => false,
               "bytes_read" => byte_size(text),
               "bytes_returned" => byte_size(text),
               "cwd" => context.worktree
             }}

          {:ok, %{"content" => text}} ->
            {exit_code, cleaned} = extract_mcp_exit_code(text)

            {:ok,
             %{
               "exit_code" => exit_code,
               "output" => cleaned,
               "truncated" => false,
               "bytes_read" => byte_size(cleaned),
               "bytes_returned" => byte_size(cleaned),
               "cwd" => context.worktree
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  defp extract_mcp_exit_code(text) when is_binary(text) do
    case Regex.run(~r/\A(.*)\n\[exit (\d+)\]\z/s, text) do
      [_, body, code] -> {String.to_integer(code), body}
      _ -> {0, text}
    end
  end

  defp extract_mcp_exit_code(other), do: {nil, inspect(other)}

  defp mcp_bridge(%Context{metadata: metadata}) when is_map(metadata) do
    Map.get(metadata, :mcp_bridge) ||
      Map.get(metadata, "mcp_bridge") ||
      Application.get_env(:ab_agent, :mcp_bridge)
  end
end
