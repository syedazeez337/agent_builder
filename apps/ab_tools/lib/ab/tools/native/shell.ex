defmodule AB.Tools.Native.Shell do
  @moduledoc """
  Native `shell` tool for running an executable directly inside the authorized
  worktree.

  Executes `command` with explicit `args` via `AB.Platform.Executable` and
  `AB.Process` without invoking a shell (`/bin/sh -c` or `cmd /c`). Launches
  every child with:

    * an explicit, symlink-verified `cwd` inside the actor's path scopes;
    * `env_mode: :clean` so inherited proxy, git selector, and credential
      variables never reach the child;
    * strict pre-launch credential rejection across `command`, `args`, `stdin`,
      and `env` overrides;
    * bounded output and explicit deadlines;
    * confirmed exit status reporting, or `{:error, {:unknown_effect, reason}}`
      whenever the child is interrupted, times out, or exceeds the process
      output ceiling before an exit status is confirmed.
  """

  @behaviour AB.Tools.Tool

  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Tools.{Context, Redact, ShellAST}
  alias AB.Tools.Native.PathGuard

  @default_max_output_bytes 64 * 1024
  @max_output_bytes_limit 256 * 1024
  @hard_process_output_bytes 1024 * 1024
  @default_command_timeout_ms 45_000
  @max_timeout_ms 86_400_000
  @poll_slice_ms 5_000
  @cleanup_confirm_ms 8_000

  @harness_default_env [
    {"CI", "true"},
    {"NO_COLOR", "1"},
    {"TERM", "dumb"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"PIP_NO_INPUT", "1"},
    {"NPM_CONFIG_YES", "true"},
    {"PYTHONUNBUFFERED", "1"},
    {"PYTHONUTF8", "1"},
    {"PYTHONIOENCODING", "utf-8"}
  ]

  @local_bin_subdirs [
    [".venv", "bin"],
    [".venv", "Scripts"],
    ["venv", "bin"],
    ["venv", "Scripts"],
    ["node_modules", ".bin"]
  ]

  @valid_env_key ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @blocked_env_names MapSet.new([
                       "http_proxy",
                       "https_proxy",
                       "all_proxy",
                       "no_proxy",
                       "ftp_proxy",
                       "bash_env",
                       "prompt_command",
                       "ifs",
                       "env",
                       "zdotdir"
                     ])

  @blocked_env_prefixes ["git_", "ld_", "dyld_"]

  @sensitive_substrings [
    "token",
    "secret",
    "password",
    "passwd",
    "api_key",
    "apikey",
    "access_key",
    "private_key",
    "_key",
    "authorization",
    "credential",
    "cookie",
    "auth",
    "proxy"
  ]

  @doc "Returns the registered tool name (`\"shell\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "shell"

  @doc "Returns the model-facing description of `shell`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Run an executable directly with explicit argv inside a directory in the worktree. " <>
      "Uses a clean environment and bounded output without a shell interpreter. " <>
      "Optional then array chains dependent sequential commands (stops on first non-zero exit). " <>
      "Optional output_mode (\"head\", \"tail\", \"head_tail\") and filter (case-insensitive substring) bound noisy output."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `shell`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["command"],
      "additionalProperties" => false,
      "properties" => %{
        "command" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
        "args" => %{
          "type" => "array",
          "items" => %{"type" => "string", "maxLength" => 16_384},
          "maxItems" => 256
        },
        "cwd" => %{"type" => "string", "minLength" => 1},
        "stdin" => %{"type" => "string", "maxLength" => 65_536},
        "env" => %{
          "type" => "object",
          "additionalProperties" => %{"type" => "string", "maxLength" => 4_096},
          "maxProperties" => 64
        },
        "timeout_ms" => %{
          "type" => "integer",
          "minimum" => 100,
          "maximum" => @max_timeout_ms
        },
        "max_output_bytes" => %{
          "type" => "integer",
          "minimum" => 64,
          "maximum" => @max_output_bytes_limit
        },
        "output_mode" => %{
          "type" => "string",
          "enum" => ["head", "tail", "head_tail"]
        },
        "filter" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 256
        },
        "then" => %{
          "type" => "array",
          "maxItems" => 7,
          "items" => %{
            "type" => "object",
            "required" => ["command"],
            "additionalProperties" => false,
            "properties" => %{
              "command" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
              "args" => %{
                "type" => "array",
                "items" => %{"type" => "string", "maxLength" => 16_384},
                "maxItems" => 256
              },
              "stdin" => %{"type" => "string", "maxLength" => 65_536}
            }
          }
        }
      }
    }
  end

  @doc "Returns `:shell` effect class."
  @spec effect_class() :: :shell
  @impl AB.Tools.Tool
  def effect_class, do: :shell

  @doc "Declares `\"cwd\"` as a path field enforced by `AB.Tools.Policy`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["cwd"]

  @doc "Process output is untrusted external data."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc """
  Executes `command` directly with `args` inside the verified `cwd` using a
  clean environment and bounded output.
  """
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline)
      when is_map(input) and is_integer(deadline) do
    command = Map.fetch!(input, "command")
    args = Map.get(input, "args", [])
    raw_cwd = Map.get(input, "cwd") || context.worktree
    stdin = Map.get(input, "stdin", "")
    raw_env = Map.get(input, "env", %{})
    requested_timeout = Map.get(input, "timeout_ms")
    max_output_bytes = Map.get(input, "max_output_bytes", @default_max_output_bytes)
    output_mode = Map.get(input, "output_mode", "head_tail")
    filter = Map.get(input, "filter")
    follow_ups = Map.get(input, "then", [])

    primary_step = %{"command" => command, "args" => args, "stdin" => stdin}
    steps = [primary_step | follow_ups]

    if args == [] and follow_ups == [] and ShellAST.compound?(command) do
      run_shell_ast(
        command,
        raw_cwd,
        raw_env,
        stdin,
        requested_timeout,
        max_output_bytes,
        output_mode,
        filter,
        context,
        deadline
      )
    else
      with {:ok, canonical_cwd} <- PathGuard.verify_directory(raw_cwd, context),
           {:ok, env_list} <- validate_env(raw_env, context),
           {:ok, prepared_steps} <- prepare_steps(steps, env_list, filter, context),
           {:ok, effective_timeout, per_command_timeout?} <-
             compute_timeout(context.clock, deadline, requested_timeout) do
        case prepared_steps do
          [{_cmd, launch}] ->
            run_process(
              launch,
              canonical_cwd,
              effective_timeout,
              per_command_timeout?,
              max_output_bytes,
              output_mode,
              filter,
              context,
              deadline
            )

          many ->
            run_chain(
              many,
              canonical_cwd,
              effective_timeout,
              per_command_timeout?,
              max_output_bytes,
              output_mode,
              filter,
              context,
              deadline
            )
        end
      end
    end
  end

  defp run_shell_ast(
         command,
         raw_cwd,
         raw_env,
         stdin,
         requested_timeout,
         max_output_bytes,
         output_mode,
         filter,
         context,
         deadline
       ) do
    with {:ok, canonical_cwd} <- PathGuard.verify_directory(raw_cwd, context),
         {:ok, base_env} <- validate_env(raw_env, context),
         {:ok, ast_steps} <- ShellAST.parse(command),
         :ok <- validate_ast_steps(ast_steps, filter, context),
         {:ok, effective_timeout, per_command_timeout?} <-
           compute_timeout(context.clock, deadline, requested_timeout) do
      chain_deadline =
        min(deadline, Clock.monotonic_time(context.clock, :millisecond) + effective_timeout)

      local_bins = existing_local_bin_dirs(context.worktree)
      path_env = build_local_path_env(local_bins)
      shared_env = @harness_default_env ++ path_env ++ base_env

      execute_ast_steps(
        ast_steps,
        canonical_cwd,
        shared_env,
        local_bins,
        stdin,
        effective_timeout,
        per_command_timeout?,
        max_output_bytes,
        output_mode,
        filter,
        context,
        chain_deadline,
        deadline,
        0,
        [],
        0
      )
    end
  end

  defp validate_ast_steps(ast_steps, filter, context) do
    Enum.reduce_while(ast_steps, :ok, fn %{pipeline: pipeline}, :ok ->
      case validate_pipeline_cmds(pipeline, filter, context) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_pipeline_cmds(pipeline, filter, context) do
    Enum.reduce_while(pipeline, :ok, fn %{env: env, program: prog, args: args}, :ok ->
      with :ok <- validate_no_nul(prog, args),
           :ok <- validate_no_credentials(prog, args, "", filter, context),
           {:ok, _} <- validate_env(Map.new(env), context) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp execute_ast_steps(
         [],
         cwd,
         _shared_env,
         _local_bins,
         _stdin,
         _timeout_ms,
         _per_cmd?,
         max_output_bytes,
         output_mode,
         _filter,
         _context,
         _chain_deadline,
         _run_deadline,
         last_code,
         outputs,
         bytes_read
       ) do
    {combined, truncated?} = finalize_chain_output(outputs, max_output_bytes, output_mode, false)

    {:ok,
     %{
       "exit_code" => last_code,
       "output" => combined,
       "truncated" => truncated?,
       "bytes_read" => bytes_read,
       "bytes_returned" => byte_size(combined),
       "cwd" => cwd
     }}
  end

  defp execute_ast_steps(
         [%{on: on, pipeline: pipeline} | rest],
         cwd,
         shared_env,
         local_bins,
         stdin,
         timeout_ms,
         per_cmd?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         chain_deadline,
         run_deadline,
         last_code,
         outputs,
         bytes_read
       ) do
    should_run? =
      case on do
        :always -> true
        :on_success -> last_code == 0
        :on_failure -> last_code != 0
      end

    if not should_run? do
      execute_ast_steps(
        rest,
        cwd,
        shared_env,
        local_bins,
        stdin,
        timeout_ms,
        per_cmd?,
        max_output_bytes,
        output_mode,
        filter,
        context,
        chain_deadline,
        run_deadline,
        last_code,
        outputs,
        bytes_read
      )
    else
      case run_ast_pipeline(
             pipeline,
             cwd,
             shared_env,
             local_bins,
             stdin,
             timeout_ms,
             per_cmd?,
             max_output_bytes,
             output_mode,
             filter,
             context,
             chain_deadline,
             run_deadline
           ) do
        {:ok, next_cwd, code, out, read_bytes} ->
          next_outputs = if out == "", do: outputs, else: [out | outputs]

          execute_ast_steps(
            rest,
            next_cwd,
            shared_env,
            local_bins,
            "",
            timeout_ms,
            per_cmd?,
            max_output_bytes,
            output_mode,
            filter,
            context,
            chain_deadline,
            run_deadline,
            code,
            next_outputs,
            bytes_read + read_bytes
          )

        {:error, _} = err ->
          err
      end
    end
  end

  defp run_ast_pipeline(
         [%{program: "cd", args: args}],
         cwd,
         _shared_env,
         _local_bins,
         _stdin,
         _timeout_ms,
         _per_cmd?,
         _max_output_bytes,
         _output_mode,
         _filter,
         context,
         _chain_deadline,
         _run_deadline
       ) do
    target =
      case args do
        [] -> context.worktree
        [dir | _] -> Path.expand(dir, cwd)
      end

    case PathGuard.verify_directory(target, context) do
      {:ok, next_cwd} -> {:ok, next_cwd, 0, "", 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_ast_pipeline(
         [first | downstream],
         cwd,
         shared_env,
         local_bins,
         stdin,
         _timeout_ms,
         per_cmd?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         chain_deadline,
         run_deadline
       ) do
    remaining = chain_deadline - Clock.monotonic_time(context.clock, :millisecond)

    if remaining <= 0 do
      {:error,
       %{
         "error" => "command_timeout",
         "timeout_ms" => 0,
         "cleanup_confirmed" => true,
         "output" => "",
         "truncated" => false,
         "bytes_read" => 0,
         "bytes_returned" => 0,
         "cwd" => cwd
       }}
    else
      with {:ok, exe} <- resolve_command(first.program, local_bins),
           {:ok, launch} <- Executable.prepare(exe, first.args, stdin) do
        cmd_launch = %{launch | env: launch.env ++ shared_env ++ first.env}
        stage_limit = if downstream == [], do: max_output_bytes, else: @max_output_bytes_limit
        stage_mode = if downstream == [], do: output_mode, else: "head"

        case run_process(
               cmd_launch,
               cwd,
               remaining,
               per_cmd?,
               stage_limit,
               stage_mode,
               if(downstream == [], do: filter, else: nil),
               context,
               run_deadline
             ) do
          {:ok, res} ->
            pipe_downstream(
              downstream,
              cwd,
              shared_env,
              local_bins,
              res["exit_code"],
              res["output"],
              res["bytes_read"],
              per_cmd?,
              max_output_bytes,
              output_mode,
              filter,
              context,
              chain_deadline,
              run_deadline
            )

          {:error, _} = err ->
            err
        end
      end
    end
  end

  defp pipe_downstream(
         [],
         cwd,
         _shared_env,
         _local_bins,
         code,
         out,
         bytes_read,
         _per_cmd?,
         _max_output_bytes,
         _output_mode,
         _filter,
         _context,
         _chain_deadline,
         _run_deadline
       ) do
    {:ok, cwd, code, out, bytes_read}
  end

  defp pipe_downstream(
         [stage | rest],
         cwd,
         shared_env,
         local_bins,
         _prev_code,
         prev_out,
         bytes_read,
         per_cmd?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         chain_deadline,
         run_deadline
       ) do
    if ShellAST.beam_filter?(stage.program) do
      {next_code, next_out} = ShellAST.apply_beam_filter(stage.program, stage.args, prev_out)

      pipe_downstream(
        rest,
        cwd,
        shared_env,
        local_bins,
        next_code,
        next_out,
        bytes_read,
        per_cmd?,
        max_output_bytes,
        output_mode,
        filter,
        context,
        chain_deadline,
        run_deadline
      )
    else
      remaining = chain_deadline - Clock.monotonic_time(context.clock, :millisecond)

      bounded_in =
        if byte_size(prev_out) > 65_536, do: binary_part(prev_out, 0, 65_536), else: prev_out

      with {:ok, exe} <- resolve_command(stage.program, local_bins),
           {:ok, launch} <- Executable.prepare(exe, stage.args, bounded_in) do
        cmd_launch = %{launch | env: launch.env ++ shared_env ++ stage.env}

        case run_process(
               cmd_launch,
               cwd,
               max(remaining, 100),
               per_cmd?,
               max_output_bytes,
               output_mode,
               if(rest == [], do: filter, else: nil),
               context,
               run_deadline
             ) do
          {:ok, res} ->
            pipe_downstream(
              rest,
              cwd,
              shared_env,
              local_bins,
              res["exit_code"],
              res["output"],
              bytes_read + res["bytes_read"],
              per_cmd?,
              max_output_bytes,
              output_mode,
              filter,
              context,
              chain_deadline,
              run_deadline
            )

          {:error, _} = err ->
            err
        end
      end
    end
  end

  defp prepare_steps(steps, env_list, filter, context) do
    local_bins = existing_local_bin_dirs(context.worktree)
    path_env = build_local_path_env(local_bins)
    base_env = @harness_default_env ++ path_env ++ env_list

    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
      cmd = Map.fetch!(step, "command")
      step_args = Map.get(step, "args", [])
      step_stdin = Map.get(step, "stdin", "")

      with :ok <- validate_no_nul(cmd, step_args),
           :ok <- validate_no_credentials(cmd, step_args, step_stdin, filter, context),
           {:ok, executable} <- resolve_command(cmd, local_bins),
           {:ok, launch} <- Executable.prepare(executable, step_args, step_stdin) do
        {:cont, {:ok, [{cmd, %{launch | env: launch.env ++ base_env}} | acc]}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      error -> error
    end
  end

  defp existing_local_bin_dirs(worktree) when is_binary(worktree) and worktree != "" do
    @local_bin_subdirs
    |> Enum.map(&Path.join([worktree | &1]))
    |> Enum.filter(&File.dir?/1)
  end

  defp existing_local_bin_dirs(_), do: []

  defp build_local_path_env([]), do: []

  defp build_local_path_env(local_bins) do
    sep = if match?({:win32, _}, :os.type()), do: ";", else: ":"
    current = System.get_env("PATH") || ""
    combined = Enum.join(local_bins ++ [current], sep)
    [{"PATH", combined}]
  end

  defp resolve_command(cmd, local_bins) do
    case resolve_in_local_bins(cmd, local_bins) do
      {:ok, executable} ->
        {:ok, executable}

      :not_found ->
        case Executable.resolve(cmd) do
          {:ok, executable} ->
            {:ok, executable}

          {:error, :enoent} ->
            if String.contains?(cmd, [" ", "&&", "||", "|", ";"]) do
              {:error, :command_must_be_executable_name}
            else
              {:error, :enoent}
            end

          other ->
            other
        end
    end
  end

  defp resolve_in_local_bins(cmd, local_bins) do
    if String.contains?(cmd, ["/", "\\"]) do
      :not_found
    else
      Enum.find_value(local_bins, :not_found, fn dir ->
        candidate = Path.join(dir, cmd)

        case Executable.resolve(candidate) do
          {:ok, executable} -> {:ok, executable}
          _ -> nil
        end
      end)
    end
  end

  defp run_chain(
         steps,
         cwd,
         timeout_ms,
         per_command_timeout?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         run_deadline
       ) do
    chain_deadline =
      min(run_deadline, Clock.monotonic_time(context.clock, :millisecond) + timeout_ms)

    total_steps = length(steps)

    do_run_chain(
      steps,
      1,
      total_steps,
      cwd,
      timeout_ms,
      per_command_timeout?,
      max_output_bytes,
      output_mode,
      filter,
      context,
      chain_deadline,
      run_deadline,
      [],
      0
    )
  end

  defp do_run_chain(
         [{cmd, launch} | rest],
         step_num,
         total_steps,
         cwd,
         total_timeout_ms,
         per_command_timeout?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         chain_deadline,
         run_deadline,
         outputs,
         bytes_read
       ) do
    remaining = chain_deadline - Clock.monotonic_time(context.clock, :millisecond)

    if remaining <= 0 do
      if per_command_timeout? and Clock.remaining(context.clock, run_deadline) > 0 do
        {combined, truncated?} =
          finalize_chain_output(outputs, max_output_bytes, output_mode, false)

        {:error,
         %{
           "error" => "command_timeout",
           "timeout_ms" => total_timeout_ms,
           "cleanup_confirmed" => true,
           "output" => combined,
           "truncated" => truncated?,
           "bytes_read" => bytes_read,
           "bytes_returned" => byte_size(combined),
           "cwd" => cwd,
           "steps_completed" => step_num - 1,
           "steps_total" => total_steps
         }}
      else
        {:error, {:unknown_effect, :timeout}}
      end
    else
      case run_process(
             launch,
             cwd,
             remaining,
             per_command_timeout?,
             max_output_bytes,
             output_mode,
             filter,
             context,
             run_deadline
           ) do
        {:ok, %{"exit_code" => 0} = res} when rest != [] ->
          entry = format_chain_step(cmd, 0, res["output"])

          do_run_chain(
            rest,
            step_num + 1,
            total_steps,
            cwd,
            total_timeout_ms,
            per_command_timeout?,
            max_output_bytes,
            output_mode,
            filter,
            context,
            chain_deadline,
            run_deadline,
            [entry | outputs],
            bytes_read + res["bytes_read"]
          )

        {:ok, %{"exit_code" => exit_code} = res} ->
          entry = format_chain_step(cmd, exit_code, res["output"])
          all_outputs = [entry | outputs]

          {combined, truncated?} =
            finalize_chain_output(all_outputs, max_output_bytes, output_mode, res["truncated"])

          {:ok,
           %{
             "exit_code" => exit_code,
             "output" => combined,
             "truncated" => truncated?,
             "bytes_read" => bytes_read + res["bytes_read"],
             "bytes_returned" => byte_size(combined),
             "cwd" => cwd,
             "steps_completed" => step_num,
             "steps_total" => total_steps
           }}

        {:error, %{"error" => "command_timeout"} = err} ->
          entry = format_chain_step(cmd, :timeout, err["output"])

          {combined, truncated?} =
            finalize_chain_output(
              [entry | outputs],
              max_output_bytes,
              output_mode,
              err["truncated"]
            )

          {:error,
           Map.merge(err, %{
             "timeout_ms" => total_timeout_ms,
             "output" => combined,
             "truncated" => truncated?,
             "bytes_read" => bytes_read + err["bytes_read"],
             "bytes_returned" => byte_size(combined),
             "steps_completed" => step_num - 1,
             "steps_total" => total_steps
           })}

        {:error, _} = err ->
          err
      end
    end
  end

  defp format_chain_step(cmd, status, output) do
    header = "$ #{cmd} [#{status}]"
    if output == "", do: header, else: header <> "\n" <> output
  end

  defp finalize_chain_output(outputs_rev, max_output_bytes, output_mode, truncated?) do
    combined = outputs_rev |> Enum.reverse() |> Enum.join("\n")

    slice_output(
      combined,
      max_output_bytes,
      output_mode,
      truncated? or byte_size(combined) > max_output_bytes
    )
  end

  defp validate_no_nul(command, args) do
    if String.contains?(command, <<0>>) or Enum.any?(args, &String.contains?(&1, <<0>>)) do
      {:error, :invalid_argv}
    else
      :ok
    end
  end

  defp validate_no_credentials(command, args, stdin, filter, context) do
    cond do
      contains_secret?(command, context) -> {:error, :credential_in_input}
      Enum.any?(args, &contains_secret?(&1, context)) -> {:error, :credential_in_input}
      contains_secret?(stdin, context) -> {:error, :credential_in_input}
      is_binary(filter) and contains_secret?(filter, context) -> {:error, :credential_in_input}
      true -> :ok
    end
  end

  defp validate_env(raw_env, context) when is_map(raw_env) do
    Enum.reduce_while(raw_env, {:ok, []}, fn {k, v}, {:ok, acc} ->
      cond do
        not is_binary(k) or not is_binary(v) ->
          {:halt, {:error, :invalid_env}}

        String.contains?(k, <<0>>) or String.contains?(v, <<0>>) ->
          {:halt, {:error, :invalid_env}}

        not Regex.match?(@valid_env_key, k) ->
          {:halt, {:error, {:invalid_env_key, k}}}

        blocked_env_key?(k) ->
          {:halt, {:error, {:forbidden_env_key, k}}}

        contains_secret?(v, context) ->
          {:halt, {:error, :credential_in_input}}

        true ->
          {:cont, {:ok, [{k, v} | acc]}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      error -> error
    end
  end

  defp blocked_env_key?(key) do
    down = String.downcase(key)

    MapSet.member?(@blocked_env_names, down) or
      Enum.any?(@blocked_env_prefixes, &String.starts_with?(down, &1)) or
      Enum.any?(@sensitive_substrings, &String.contains?(down, &1))
  end

  defp contains_secret?("", _context), do: false

  defp contains_secret?(text, context) when is_binary(text) do
    Redact.redact_string(text, context) != text
  end

  defp compute_timeout(clock, deadline, requested_timeout) do
    remaining = deadline - Clock.monotonic_time(clock, :millisecond)

    cond do
      remaining <= 0 ->
        {:error, :timeout}

      is_integer(requested_timeout) and requested_timeout < remaining ->
        {:ok, requested_timeout, true}

      is_integer(requested_timeout) ->
        {:ok, min(remaining, requested_timeout), false}

      true ->
        if remaining > 5_000 do
          {:ok, min(@default_command_timeout_ms, remaining - 5_000), true}
        else
          {:ok, min(remaining, @max_timeout_ms), false}
        end
    end
  end

  defp run_process(
         launch,
         cwd,
         timeout_ms,
         per_command_timeout?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         deadline
       ) do
    hard_limit =
      if output_mode != "head" or is_binary(filter) do
        @hard_process_output_bytes
      else
        min(max(max_output_bytes * 4, max_output_bytes + 65_536), @hard_process_output_bytes)
      end

    effective_deadline =
      min(deadline, Clock.monotonic_time(context.clock, :millisecond) + timeout_ms)

    case AB.Process.start(launch,
           timeout: timeout_ms,
           max_output_bytes: hard_limit,
           format: :bytes,
           stdin: :close,
           cwd: cwd,
           env_mode: :clean
         ) do
      {:ok, job} ->
        try do
          drain_job(
            job,
            cwd,
            timeout_ms,
            per_command_timeout?,
            max_output_bytes,
            output_mode,
            filter,
            context,
            effective_deadline,
            deadline,
            [],
            0,
            0,
            false
          )
        after
          _ = AB.Process.cancel(job)
        end

      {:error, reason} ->
        {:error, {:process_start_failed, reason}}
    end
  end

  defp drain_job(
         job,
         cwd,
         timeout_ms,
         per_command_timeout?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         effective_deadline,
         run_deadline,
         chunks,
         bytes_kept,
         total_bytes,
         truncated?
       ) do
    remaining = effective_deadline - Clock.monotonic_time(context.clock, :millisecond)

    if remaining <= 0 do
      handle_timeout(
        job,
        cwd,
        timeout_ms,
        per_command_timeout?,
        false,
        max_output_bytes,
        output_mode,
        filter,
        context,
        run_deadline,
        chunks,
        bytes_kept,
        total_bytes,
        truncated?
      )
    else
      wait_ms = min(remaining, @poll_slice_ms)

      case AB.Process.next(job, wait_ms) do
        {:ok, {:data, chunk}} ->
          # Keep a 4 KiB redaction margin past max_output_bytes so secrets or PEM
          # blocks straddling the truncation boundary are redacted before slicing.
          # When tail/head_tail/filter is requested, buffer up to the hard ceiling
          # so trailing failure lines or matching lines are preserved accurately.
          buffer_limit =
            if output_mode != "head" or is_binary(filter),
              do: @hard_process_output_bytes,
              else: min(max_output_bytes + 4_096, @hard_process_output_bytes)

          {next_chunks, next_kept, next_truncated?} =
            append_bounded(chunks, bytes_kept, chunk, buffer_limit, truncated?)

          drain_job(
            job,
            cwd,
            timeout_ms,
            per_command_timeout?,
            max_output_bytes,
            output_mode,
            filter,
            context,
            effective_deadline,
            run_deadline,
            next_chunks,
            next_kept,
            total_bytes + byte_size(chunk),
            next_truncated?
          )

        {:ok, {:exit, exit_code}} ->
          {redacted_output, final_truncated?} =
            format_captured_output(
              chunks,
              bytes_kept,
              max_output_bytes,
              output_mode,
              filter,
              context,
              truncated?
            )

          {:ok,
           %{
             "exit_code" => exit_code,
             "output" => redacted_output,
             "truncated" => final_truncated?,
             "bytes_read" => total_bytes,
             "bytes_returned" => byte_size(redacted_output),
             "cwd" => cwd
           }}

        {:error, :receive_timeout} ->
          drain_job(
            job,
            cwd,
            timeout_ms,
            per_command_timeout?,
            max_output_bytes,
            output_mode,
            filter,
            context,
            effective_deadline,
            run_deadline,
            chunks,
            bytes_kept,
            total_bytes,
            truncated?
          )

        {:error, :timeout} ->
          handle_timeout(
            job,
            cwd,
            timeout_ms,
            per_command_timeout?,
            true,
            max_output_bytes,
            output_mode,
            filter,
            context,
            run_deadline,
            chunks,
            bytes_kept,
            total_bytes,
            truncated?
          )

        {:error, :output_limit} ->
          {redacted_output, _} =
            format_captured_output(
              chunks,
              bytes_kept,
              max_output_bytes,
              output_mode,
              filter,
              context,
              true
            )

          {:error,
           %{
             "error" => "output_limit_exceeded",
             "cleanup_confirmed" => true,
             "output" => redacted_output,
             "truncated" => true,
             "bytes_read" => total_bytes,
             "bytes_returned" => byte_size(redacted_output),
             "cwd" => cwd
           }}

        {:error, :spawn_failed} ->
          {:error, :spawn_failed}

        {:error, reason} ->
          {:error, {:unknown_effect, reason}}
      end
    end
  end

  defp handle_timeout(
         job,
         cwd,
         timeout_ms,
         per_command_timeout?,
         already_terminated?,
         max_output_bytes,
         output_mode,
         filter,
         context,
         run_deadline,
         chunks,
         bytes_kept,
         total_bytes,
         truncated?
       ) do
    run_remaining = Clock.remaining(context.clock, run_deadline)

    if per_command_timeout? and run_remaining > 0 do
      cleanup =
        if already_terminated?,
          do: :confirmed,
          else: confirm_cancel(job, context.clock, run_deadline)

      case cleanup do
        :confirmed ->
          {redacted_output, final_truncated?} =
            format_captured_output(
              chunks,
              bytes_kept,
              max_output_bytes,
              output_mode,
              filter,
              context,
              truncated?
            )

          {:error,
           %{
             "error" => "command_timeout",
             "timeout_ms" => timeout_ms,
             "cleanup_confirmed" => true,
             "output" => redacted_output,
             "truncated" => final_truncated?,
             "bytes_read" => total_bytes,
             "bytes_returned" => byte_size(redacted_output),
             "cwd" => cwd
           }}

        :unconfirmed ->
          {:error, {:unknown_effect, :timeout}}
      end
    else
      {:error, {:unknown_effect, :timeout}}
    end
  end

  defp confirm_cancel(job, clock, run_deadline) do
    case AB.Process.cancel(job) do
      :ok ->
        drain_until_terminal(
          job,
          clock,
          min(run_deadline, Clock.monotonic_time(clock, :millisecond) + @cleanup_confirm_ms)
        )

      {:error, :closed} ->
        :confirmed

      {:error, _} ->
        :unconfirmed
    end
  end

  defp drain_until_terminal(job, clock, cleanup_deadline) do
    remaining = cleanup_deadline - Clock.monotonic_time(clock, :millisecond)

    if remaining <= 0 do
      :unconfirmed
    else
      case AB.Process.next(job, min(remaining, 2_000)) do
        {:ok, {:data, _chunk}} -> drain_until_terminal(job, clock, cleanup_deadline)
        {:ok, {:exit, _code}} -> :confirmed
        {:error, reason} when reason in [:cancelled, :timeout, :closed] -> :confirmed
        {:error, :receive_timeout} -> drain_until_terminal(job, clock, cleanup_deadline)
        {:error, _} -> :unconfirmed
      end
    end
  end

  defp format_captured_output(
         chunks,
         bytes_kept,
         max_output_bytes,
         output_mode,
         filter,
         context,
         truncated?
       ) do
    raw_output =
      chunks
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> sanitize_utf8()

    redacted_full = Redact.redact_string(raw_output, context)
    filtered = apply_line_filter(redacted_full, filter)

    slice_output(
      filtered,
      max_output_bytes,
      output_mode,
      truncated? or (is_nil(filter) and bytes_kept > max_output_bytes) or
        byte_size(filtered) > max_output_bytes
    )
  end

  defp apply_line_filter(text, nil), do: text

  defp apply_line_filter(text, filter) when is_binary(filter) do
    needle = String.downcase(filter)

    text
    |> String.split("\n")
    |> Enum.filter(&String.contains?(String.downcase(&1), needle))
    |> Enum.join("\n")
  end

  defp slice_output(binary, max_bytes, _mode, truncated?) when byte_size(binary) <= max_bytes do
    {binary, truncated?}
  end

  defp slice_output(binary, max_bytes, "tail", _truncated?) do
    start = byte_size(binary) - max_bytes
    slice = binary_part(binary, start, max_bytes)
    {trim_incomplete_utf8_head(slice), true}
  end

  defp slice_output(binary, max_bytes, "head_tail", _truncated?) do
    marker = "\n...[truncated]...\n"
    usable = max(max_bytes - byte_size(marker), 0)
    head_len = div(usable, 2)
    tail_len = usable - head_len

    if head_len == 0 or tail_len == 0 do
      truncate_utf8(binary, max_bytes, true)
    else
      head = binary_part(binary, 0, head_len) |> trim_incomplete_utf8()

      tail =
        binary_part(binary, byte_size(binary) - tail_len, tail_len) |> trim_incomplete_utf8_head()

      {head <> marker <> tail, true}
    end
  end

  defp slice_output(binary, max_bytes, _head, truncated?) do
    truncate_utf8(binary, max_bytes, truncated?)
  end

  defp trim_incomplete_utf8_head(binary) do
    if String.valid?(binary) do
      binary
    else
      size = byte_size(binary)
      if size <= 1, do: "", else: trim_incomplete_utf8_head(binary_part(binary, 1, size - 1))
    end
  end

  defp append_bounded(chunks, bytes_kept, chunk, max_output_bytes, truncated?) do
    room = max_output_bytes - bytes_kept

    cond do
      room <= 0 ->
        {chunks, bytes_kept, true}

      byte_size(chunk) <= room ->
        {[chunk | chunks], bytes_kept + byte_size(chunk), truncated?}

      true ->
        prefix = binary_part(chunk, 0, room)
        {[prefix | chunks], max_output_bytes, true}
    end
  end

  defp truncate_utf8(binary, max_bytes, truncated?) when byte_size(binary) <= max_bytes do
    {binary, truncated?}
  end

  defp truncate_utf8(binary, max_bytes, _truncated?) do
    slice = binary_part(binary, 0, max_bytes)
    {trim_incomplete_utf8(slice), true}
  end

  defp trim_incomplete_utf8(binary) do
    if String.valid?(binary) do
      binary
    else
      size = byte_size(binary)
      if size <= 1, do: "", else: trim_incomplete_utf8(binary_part(binary, 0, size - 1))
    end
  end

  defp sanitize_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      binary
      |> String.chunk(:valid)
      |> Enum.map(fn part -> if String.valid?(part), do: part, else: "\uFFFD" end)
      |> IO.iodata_to_binary()
    end
  end
end
