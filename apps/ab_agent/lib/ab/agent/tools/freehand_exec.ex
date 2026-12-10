defmodule AB.Agent.Tools.FreehandExec do
  @moduledoc """
  Cross-platform single-command shell tool for `mode: :freehand`.

  Resolves `bash` (or `sh`) on Unix and `pwsh` (or `powershell`) on Windows, then
  delegates execution to `AB.Tools.Native.Shell` so every command inherits
  `AB.Process` supervision, `env_mode: :clean`, credential rejection, secret
  redaction, bounded output, and guaranteed process-group reaping.
  """

  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.PwshSession
  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Tools.{Context, Redact}
  alias AB.Tools.Native.{PathGuard, Shell}

  @default_timeout_s 120
  @max_timeout_s 86_400
  @max_output_bytes 65_536

  @doc "Returns the registered tool name (`\"bash\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "bash"

  @doc "Returns the model-facing description of the FreeHand command tool."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Run a command in the worktree (bash -lc on Unix, PowerShell on Windows). " <>
      "Returns combined stdout+stderr and exit_code. Pass timeout_s (1-86400) to override the 120s default."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `bash`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["command"],
      "additionalProperties" => false,
      "properties" => %{
        "command" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_384},
        "timeout_s" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_timeout_s},
        "description" => %{"type" => "string", "maxLength" => 512}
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

  @doc "Executes `command` in `context.worktree` via persistent `PwshSession` on Windows or `AB.Tools.Native.Shell`."
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    command = Map.fetch!(input, "command")
    timeout_ms = Map.get(input, "timeout_s", @default_timeout_s) * 1_000

    if use_pwsh_session?() do
      call_pwsh_session(command, timeout_ms, context, deadline)
    else
      with {:ok, program, args} <- resolve_shell(command) do
        Shell.call(
          %{
            "command" => program,
            "args" => args,
            "cwd" => context.worktree,
            "timeout_ms" => timeout_ms,
            "max_output_bytes" => @max_output_bytes,
            "output_mode" => "head_tail"
          },
          context,
          deadline
        )
      end
    end
  end

  defp use_pwsh_session? do
    match?({:win32, _}, :os.type()) and
      not is_binary_nonempty?(System.get_env("AB_DOCKER_CONTAINER")) and
      Application.get_env(:ab_agent, :pwsh_session_enabled, true) and
      Process.whereis(AB.Agent.Sessions) != nil
  end

  defp is_binary_nonempty?(v) when is_binary(v) and v != "", do: true
  defp is_binary_nonempty?(_), do: false

  defp call_pwsh_session(command, requested_timeout_ms, %Context{} = context, deadline) do
    remaining = Clock.remaining(context.clock, deadline)

    cond do
      remaining <= 0 ->
        {:error, :timeout}

      String.contains?(command, <<0>>) ->
        {:error, :invalid_argv}

      Redact.redact_string(command, context) != command ->
        {:error, :credential_in_input}

      true ->
        with {:ok, canonical_cwd} <- PathGuard.verify_directory(context.worktree, context) do
          case try_builtin_fast_path(command, canonical_cwd, context) do
            {:ok, res} ->
              {:ok, res}

            :fallback ->
              effective_timeout = min(requested_timeout_ms, max(remaining - 2_000, 100))
              session_key = {canonical_cwd, context.actor}

              case PwshSession.exec(
                     session_key,
                     command,
                     canonical_cwd,
                     effective_timeout,
                     @max_output_bytes
                   ) do
                {:ok, res} ->
                  {output, truncated?} =
                    redact_and_slice(res["output"], @max_output_bytes, res["truncated"], context)

                  {:ok,
                   %{
                     "exit_code" => res["exit_code"],
                     "output" => output,
                     "truncated" => truncated?,
                     "bytes_read" => res["bytes_read"],
                     "bytes_returned" => byte_size(output),
                     "cwd" => canonical_cwd
                   }}

                {:error, %{"error" => _} = structured_err} ->
                  {output, truncated?} =
                    redact_and_slice(
                      structured_err["output"] || "",
                      @max_output_bytes,
                      structured_err["truncated"] || false,
                      context
                    )

                  {:error,
                   Map.merge(structured_err, %{
                     "output" => output,
                     "truncated" => truncated?,
                     "bytes_returned" => byte_size(output)
                   })}

                {:error, reason} ->
                  {:error, {:process_start_failed, reason}}
              end
          end
        end
    end
  end

  # In-process pure-BEAM fast path for trivial side-effect-free shell builtins
  # (no pipes, redirections, subshells, variables, or metacharacters) (#153, #154).
  @shell_meta ~r/[|&;<>`$()\\*?\r\n]/

  defp try_builtin_fast_path(command, canonical_cwd, context) do
    trimmed = String.trim(command)

    if Regex.match?(@shell_meta, trimmed) do
      :fallback
    else
      case trimmed do
        cmd when cmd in ["pwd", "Get-Location"] ->
          builtin_ok(canonical_cwd <> "\n", canonical_cwd, context)

        "true" ->
          builtin_ok("", canonical_cwd, context)

        "false" ->
          {:ok,
           %{
             "exit_code" => 1,
             "output" => "",
             "truncated" => false,
             "bytes_read" => 0,
             "bytes_returned" => 0,
             "cwd" => canonical_cwd
           }}

        "Write-Output " <> rest ->
          builtin_echo(rest, canonical_cwd, context)

        "echo " <> rest ->
          builtin_echo(rest, canonical_cwd, context)

        _ ->
          :fallback
      end
    end
  end

  defp builtin_echo(raw, canonical_cwd, context) do
    arg = String.trim(raw)

    text =
      cond do
        String.starts_with?(arg, "'") and String.ends_with?(arg, "'") and byte_size(arg) >= 2 ->
          binary_part(arg, 1, byte_size(arg) - 2)

        String.starts_with?(arg, "\"") and String.ends_with?(arg, "\"") and byte_size(arg) >= 2 ->
          binary_part(arg, 1, byte_size(arg) - 2)

        not String.contains?(arg, ["'", "\""]) ->
          arg

        true ->
          :fallback
      end

    case text do
      :fallback -> :fallback
      val -> builtin_ok(val <> "\n", canonical_cwd, context)
    end
  end

  defp builtin_ok(raw_output, canonical_cwd, context) do
    {output, truncated?} = redact_and_slice(raw_output, @max_output_bytes, false, context)

    {:ok,
     %{
       "exit_code" => 0,
       "output" => output,
       "truncated" => truncated?,
       "bytes_read" => byte_size(raw_output),
       "bytes_returned" => byte_size(output),
       "cwd" => canonical_cwd
     }}
  end

  defp redact_and_slice(raw, max_bytes, truncated?, context) do
    redacted = Redact.redact_string(raw, context)

    if byte_size(redacted) <= max_bytes do
      {redacted, truncated?}
    else
      marker = "\n...[truncated]...\n"
      usable = max(max_bytes - byte_size(marker), 0)
      head_len = div(usable, 2)
      tail_len = usable - head_len

      head = binary_part(redacted, 0, head_len) |> trim_invalid_utf8_tail()

      tail =
        binary_part(redacted, byte_size(redacted) - tail_len, tail_len)
        |> trim_invalid_utf8_head()

      {head <> marker <> tail, true}
    end
  end

  defp trim_invalid_utf8_tail(bin) do
    if String.valid?(bin),
      do: bin,
      else:
        if(byte_size(bin) <= 1,
          do: "",
          else: trim_invalid_utf8_tail(binary_part(bin, 0, byte_size(bin) - 1))
        )
  end

  defp trim_invalid_utf8_head(bin) do
    if String.valid?(bin),
      do: bin,
      else:
        if(byte_size(bin) <= 1,
          do: "",
          else: trim_invalid_utf8_head(binary_part(bin, 1, byte_size(bin) - 1))
        )
  end

  defp resolve_shell(command) do
    case System.get_env("AB_DOCKER_CONTAINER") do
      container when is_binary(container) and container != "" ->
        workdir = System.get_env("AB_DOCKER_WORKDIR") || "/app"

        with {:ok, exe} <- resolve_first(["docker"]) do
          {:ok, exe, ["exec", "-w", workdir, container, "bash", "-lc", command]}
        end

      _ ->
        resolve_local_shell(command)
    end
  end

  defp resolve_local_shell(command) do
    case :os.type() do
      {:win32, _} ->
        case resolve_first(["pwsh", "powershell"]) do
          {:ok, exe} -> {:ok, exe, ["-NoProfile", "-NonInteractive", "-Command", command]}
          error -> error
        end

      _ ->
        case resolve_first(["bash", "sh"]) do
          {:ok, exe} ->
            flag = if exe == "bash", do: "-lc", else: "-c"
            {:ok, exe, [flag, command]}

          error ->
            error
        end
    end
  end

  defp resolve_first([]), do: {:error, :shell_not_found}

  defp resolve_first([name | rest]) do
    case Executable.resolve(name) do
      {:ok, _resolved} -> {:ok, name}
      {:error, _} -> resolve_first(rest)
    end
  end
end
