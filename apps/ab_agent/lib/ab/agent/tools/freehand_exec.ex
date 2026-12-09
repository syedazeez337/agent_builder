defmodule AB.Agent.Tools.FreehandExec do
  @moduledoc """
  Cross-platform single-command shell tool for `mode: :freehand`.

  Resolves `bash` (or `sh`) on Unix and `pwsh` (or `powershell`) on Windows, then
  delegates execution to `AB.Tools.Native.Shell` so every command inherits
  `AB.Process` supervision, `env_mode: :clean`, credential rejection, secret
  redaction, bounded output, and guaranteed process-group reaping.
  """

  @behaviour AB.Tools.Tool

  alias AB.Platform.Executable
  alias AB.Tools.Context
  alias AB.Tools.Native.Shell

  @default_timeout_s 120
  @max_timeout_s 86_400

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

  @doc "Executes `command` in `context.worktree` via `AB.Tools.Native.Shell`."
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    command = Map.fetch!(input, "command")
    timeout_ms = Map.get(input, "timeout_s", @default_timeout_s) * 1_000

    with {:ok, program, args} <- resolve_shell(command) do
      Shell.call(
        %{
          "command" => program,
          "args" => args,
          "cwd" => context.worktree,
          "timeout_ms" => timeout_ms,
          "max_output_bytes" => 65_536,
          "output_mode" => "head_tail"
        },
        context,
        deadline
      )
    end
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
