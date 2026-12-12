defmodule AB.Tools.Elish do
  @moduledoc """
  Unified pure-Elixir fast shell engine (`elish`) shared by `ab_agent` and
  `ab_mcp`.

  Executes commands through a 3-tier fast path with zero duplication:

  1. **In-process BEAM builtins & streaming pipelines** (`AB.Tools.Elish.Builtins`):
     executes `rg`, `grep`, `fd`, `find`, `cat`, `head`, `tail`, `wc`, `ls`,
     `sort`, `uniq`, `cut`, `tr`, `sed`, `jq`, `xargs`, `outline`, `slice`,
     `diff`, `digest`, `stat`, `tee`, `mkdir`, `rm`, `cp`, `mv`, `echo`, `pwd`,
     and injected `fetch` directly over `AB.Tools.FileCache` and BEAM schedulers.
  2. **Direct external executable** (`AB.Tools.Native.Shell` + `AB.Process.WinDaemon`):
     for single external commands without shell syntax (such as `git status` or
     `python --version`), skips shell startup completely and launches directly
     under the persistent `WinDaemon` with `KILL_ON_JOB_CLOSE` Job Objects.
  3. **Persistent shell fallback** (`AB.Tools.PwshSession` on Windows, `bash`/`sh`
     via `AB.Tools.Native.Shell` on Unix): handles arbitrary shell scripts,
     control flow, and variable expansions.

  Also provides `run_batch/4` for parallel and DAG-ordered batch execution with
  bounded concurrency, `fail_fast`, `$OUT_<id>` substitution, secret redaction,
  and output byte budgeting.
  """

  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Tools.{Context, PwshSession, Redact}
  alias AB.Tools.Elish.{Builtins, Parser}
  alias AB.Tools.Native.{Digest, PathGuard, Shell}

  @default_timeout_ms 30_000
  @default_max_output_bytes 16_384
  @default_batch_max_bytes 8_800
  @max_batch_concurrency min(System.schedulers_online() * 2, 32)

  @type run_result :: %{
          required(String.t()) => term()
        }

  @doc """
  Attempts to execute `command` purely in-process using `AB.Tools.Elish.Builtins`.

  Returns `{:ok, result}`, `{:error, reason}`, or `:fallback` when the command
  requires an external executable or full shell interpreter.
  """
  @spec try_builtin(String.t(), String.t(), Context.t(), keyword()) ::
          {:ok, run_result()} | {:error, term()} | :fallback
  def try_builtin(command, canonical_cwd, %Context{} = context, opts \\ [])
      when is_binary(command) and is_binary(canonical_cwd) and is_list(opts) do
    max_output_bytes = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)
    compact? = Keyword.get(opts, :compact, false)

    deadline =
      Keyword.get(opts, :deadline, Clock.monotonic_time(context.clock) + @default_timeout_ms)

    case Parser.parse(command) do
      {:ok, parsed} ->
        case Builtins.execute_chain(parsed, canonical_cwd, context, deadline, opts) do
          {:ok, %{exit_code: code, output: raw_out}} ->
            {:ok,
             format_output(
               raw_out,
               code,
               canonical_cwd,
               max_output_bytes,
               compact?,
               context,
               :builtin
             )}

          :fallback ->
            :fallback

          {:error, _} = err ->
            err
        end

      :fallback ->
        :fallback
    end
  end

  @doc """
  Executes `command` in `cwd` using the 3-tier `elish` fast path.

  Options:
    * `:timeout_ms` - per-command timeout in milliseconds (default `30_000`)
    * `:max_output_bytes` - max response bytes (default `16_384`; `0` disables truncation)
    * `:compact` - when `true`, condenses output via `AB.Tools.Native.Digest` (default `false`)
    * `:deadline` - monotonic deadline from `context.clock`
    * `:fetch_fn` - optional 2-arity function implementing the `fetch` builtin
    * `:session_key` - optional key for persistent `PwshSession`
  """
  @spec run(String.t(), String.t(), Context.t(), keyword()) ::
          {:ok, run_result()} | {:error, term()}
  def run(command, cwd, %Context{} = context, opts \\ [])
      when is_binary(command) and is_binary(cwd) and is_list(opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_output_bytes = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)
    compact? = Keyword.get(opts, :compact, false)
    deadline = Keyword.get(opts, :deadline, Clock.monotonic_time(context.clock) + timeout_ms)

    :telemetry.span([:ab, :elish, :run], %{actor: context.actor.id}, fn ->
      result =
        cond do
          Clock.remaining(context.clock, deadline) <= 0 ->
            {:error, :timeout}

          String.contains?(command, <<0>>) ->
            {:error, :invalid_argv}

          Redact.redact_string(command, context) != command ->
            {:error, :credential_in_input}

          true ->
            normalized_cwd = Parser.normalize_path(cwd)

            with {:ok, canonical_cwd} <- verify_directory_cached(normalized_cwd, context) do
              execute_three_tier(
                command,
                canonical_cwd,
                context,
                timeout_ms,
                max_output_bytes,
                compact?,
                deadline,
                opts
              )
            end
        end

      tier =
        case result do
          {:ok, %{"tier" => t}} -> t
          _ -> "error"
        end

      {result, %{tier: tier}}
    end)
  end

  @doc """
  Executes a batch of commands in parallel or DAG dependency order.

  Accepts either:
    * a list of command strings (`["rg foo", "fd -e ex"]`), or
    * a list of job maps (`%{"id" => "a", "cmd" => "...", "cwd" => ..., "after" => [...], "after_any" => [...]}`).

  Supports `$OUT_<id>` substitution from completed predecessor jobs, `fail_fast`,
  bounded `max_concurrency`, and total response byte budgeting.
  """
  @spec run_batch([String.t() | map()], String.t(), Context.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_batch(raw_jobs, default_cwd, %Context{} = context, opts \\ [])
      when is_list(raw_jobs) and is_binary(default_cwd) and is_list(opts) do
    max_concurrency =
      opts
      |> Keyword.get(:max_concurrency, @max_batch_concurrency)
      |> max(1)
      |> min(32)

    default_timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_output_bytes = Keyword.get(opts, :max_output_bytes, @default_batch_max_bytes)
    fail_fast? = Keyword.get(opts, :fail_fast, false)
    compact? = Keyword.get(opts, :compact, false)

    :telemetry.span([:ab, :elish, :batch], %{count: length(raw_jobs)}, fn ->
      with {:ok, jobs} <- normalize_batch_jobs(raw_jobs, default_cwd, default_timeout_ms),
           :ok <- validate_dag(jobs) do
        results_map =
          execute_dag(
            jobs,
            %{},
            context,
            max_concurrency,
            fail_fast?,
            compact?,
            opts
          )

        ordered = Enum.map(jobs, fn j -> Map.fetch!(results_map, j.id) end)
        {budgeted, truncated?} = apply_batch_budget(ordered, max_output_bytes)

        all_ok? = Enum.all?(budgeted, fn r -> r["exit_code"] == 0 end)

        payload = %{
          "ok" => all_ok?,
          "count" => length(budgeted),
          "truncated" => truncated?,
          "results" => budgeted
        }

        {{:ok, payload}, %{count: length(budgeted), ok: all_ok?}}
      else
        {:error, _} = err -> {err, %{error: true}}
      end
    end)
  end

  # --- 3-Tier Execution ---

  defp execute_three_tier(
         command,
         canonical_cwd,
         context,
         timeout_ms,
         max_output_bytes,
         compact?,
         deadline,
         opts
       ) do
    case Parser.parse(command) do
      {:ok, parsed} ->
        case Builtins.execute_chain(parsed, canonical_cwd, context, deadline, opts) do
          {:ok, %{exit_code: code, output: raw_out}} ->
            {:ok,
             format_output(
               raw_out,
               code,
               canonical_cwd,
               max_output_bytes,
               compact?,
               context,
               :builtin
             )}

          {:error, _} = err ->
            err

          :fallback ->
            maybe_direct_exec_or_shell(
              parsed,
              command,
              canonical_cwd,
              context,
              timeout_ms,
              max_output_bytes,
              compact?,
              deadline,
              opts
            )
        end

      :fallback ->
        case try_heredoc(command, canonical_cwd, context) do
          {:ok, res} ->
            {:ok, res}

          {:error, _} = err ->
            err

          :fallback ->
            run_shell_fallback(
              command,
              canonical_cwd,
              context,
              timeout_ms,
              max_output_bytes,
              compact?,
              deadline,
              opts
            )
        end
    end
  end

  # Tier 2: Single external executable with no pipes/redirects (e.g. `git status`,
  # `python --version`) -> launch directly via Shell/WinDaemon without shell wrapper.
  defp verify_directory_cached(path, context) do
    now = System.monotonic_time(:millisecond)
    key = {:elish_dir_ok, context.worktree, path}

    if :ets.whereis(AB.Tools.FileCache) != :undefined do
      case :ets.lookup(AB.Tools.FileCache, key) do
        [{^key, _m, _s, canonical, exp}] when exp > now ->
          {:ok, canonical}

        _ ->
          with {:ok, canonical} <- PathGuard.verify_directory(path, context) do
            :ets.insert(
              AB.Tools.FileCache,
              {key, 0, byte_size(canonical), canonical, now + 2_000}
            )

            {:ok, canonical}
          end
      end
    else
      PathGuard.verify_directory(path, context)
    end
  rescue
    ArgumentError -> PathGuard.verify_directory(path, context)
  end

  defp direct_port_safe?(resolved_path) do
    ext = resolved_path |> Path.extname() |> String.downcase()
    not (match?({:win32, _}, :os.type()) and ext in [".bat", ".cmd"])
  end

  defp run_direct_port(
         resolved_path,
         args,
         canonical_cwd,
         context,
         timeout_ms,
         max_output_bytes,
         compact?,
         deadline
       ) do
    remaining = Clock.remaining(context.clock, deadline)
    eff_timeout = min(timeout_ms, max(remaining, 1))

    hard_cap =
      if max_output_bytes == 0, do: 4 * 1024 * 1024, else: max(max_output_bytes * 4, 256 * 1024)

    port_opts =
      [
        {:args, args},
        {:cd, canonical_cwd},
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :eof
      ] ++ if(match?({:win32, _}, :os.type()), do: [:hide], else: [])

    port = Port.open({:spawn_executable, resolved_path}, port_opts)

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    port_deadline = System.monotonic_time(:millisecond) + eff_timeout

    case collect_port_output(port, port_deadline, hard_cap, 0, [], nil, false) do
      {:ok, code, raw_out} ->
        {:ok,
         format_output(
           raw_out,
           code,
           canonical_cwd,
           max_output_bytes,
           compact?,
           context,
           :direct
         )}

      {:error, :timeout, partial_out} ->
        reap_port_tree(port, os_pid)

        {:error,
         %{
           "error" => "command_timeout",
           "timeout_ms" => eff_timeout,
           "cleanup_confirmed" => true,
           "output" => Redact.redact_string(partial_out, context),
           "cwd" => canonical_cwd
         }}
    end
  rescue
    e -> {:error, {:port_open_failed, Exception.message(e)}}
  end

  defp collect_port_output(port, deadline, hard_cap, bytes, acc, exit_code, eof?) do
    cond do
      exit_code != nil and eof? ->
        safe_close_port(port)
        {:ok, exit_code, IO.iodata_to_binary(Enum.reverse(acc))}

      true ->
        rem_ms =
          if exit_code != nil do
            # Post-exit pipe-hang guard: at most 80ms to drain buffered output, then break.
            min(80, max(deadline - System.monotonic_time(:millisecond), 0))
          else
            max(deadline - System.monotonic_time(:millisecond), 0)
          end

        receive do
          {^port, {:data, chunk}} ->
            if bytes < hard_cap do
              take = min(byte_size(chunk), hard_cap - bytes)
              part = if take == byte_size(chunk), do: chunk, else: binary_part(chunk, 0, take)

              collect_port_output(
                port,
                deadline,
                hard_cap,
                bytes + take,
                [part | acc],
                exit_code,
                eof?
              )
            else
              collect_port_output(port, deadline, hard_cap, bytes, acc, exit_code, eof?)
            end

          {^port, :eof} ->
            collect_port_output(port, deadline, hard_cap, bytes, acc, exit_code, true)

          {^port, {:exit_status, code}} ->
            collect_port_output(port, deadline, hard_cap, bytes, acc, code, eof?)
        after
          rem_ms ->
            if exit_code != nil do
              safe_close_port(port)
              {:ok, exit_code, IO.iodata_to_binary(Enum.reverse(acc))}
            else
              {:error, :timeout, IO.iodata_to_binary(Enum.reverse(acc))}
            end
        end
    end
  end

  defp safe_close_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
  rescue
    _ -> :ok
  end

  defp reap_port_tree(port, os_pid) do
    safe_close_port(port)

    if is_integer(os_pid) do
      if match?({:win32, _}, :os.type()) do
        System.cmd("taskkill", ["/T", "/F", "/PID", Integer.to_string(os_pid)],
          stderr_to_stdout: true
        )
      else
        System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp resolve_executable_cached(program) do
    now = System.monotonic_time(:millisecond)
    key = {:exec_resolve, program}

    cached =
      if :ets.whereis(AB.Tools.FileCache) != :undefined do
        case :ets.lookup(AB.Tools.FileCache, key) do
          [{^key, _m, _s, path, exp}] when exp > now -> {:ok, path}
          _ -> :miss
        end
      else
        :miss
      end

    case cached do
      {:ok, _} = ok ->
        ok

      :miss ->
        case Executable.resolve(program) do
          {:ok, %Executable{path: path}} ->
            if :ets.whereis(AB.Tools.FileCache) != :undefined do
              :ets.insert(AB.Tools.FileCache, {key, 0, byte_size(path), path, now + 10_000})
            end

            {:ok, path}

          {:error, _} = err ->
            err
        end
    end
  rescue
    ArgumentError ->
      case Executable.resolve(program) do
        {:ok, %Executable{path: path}} -> {:ok, path}
        err -> err
      end
  end

  defp maybe_direct_exec_or_shell(
         {:chain, [{:start, [%{argv: [program | args], redirects: []}]}]},
         command,
         canonical_cwd,
         context,
         timeout_ms,
         max_output_bytes,
         compact?,
         deadline,
         opts
       ) do
    case resolve_executable_cached(program) do
      {:ok, resolved_path} ->
        if direct_port_safe?(resolved_path) do
          run_direct_port(
            resolved_path,
            args,
            canonical_cwd,
            context,
            timeout_ms,
            max_output_bytes,
            compact?,
            deadline
          )
        else
          shell_max = if max_output_bytes == 0, do: 1_048_576, else: max(max_output_bytes, 4_096)

          case Shell.call(
                 %{
                   "command" => resolved_path,
                   "args" => args,
                   "cwd" => canonical_cwd,
                   "timeout_ms" => timeout_ms,
                   "max_output_bytes" => shell_max,
                   "output_mode" => if(compact?, do: "digest", else: "head_tail")
                 },
                 context,
                 deadline
               ) do
            {:ok, res} ->
              raw_out = res["output"] || (res["stdout"] || "") <> (res["stderr"] || "")

              {:ok,
               format_output(
                 raw_out,
                 res["exit_code"],
                 canonical_cwd,
                 max_output_bytes,
                 compact?,
                 context,
                 :direct
               )}

            {:error, _} = err ->
              err
          end
        end

      {:error, _} ->
        run_shell_fallback(
          command,
          canonical_cwd,
          context,
          timeout_ms,
          max_output_bytes,
          compact?,
          deadline,
          opts
        )
    end
  end

  defp maybe_direct_exec_or_shell(
         _parsed,
         command,
         canonical_cwd,
         context,
         timeout_ms,
         max_output_bytes,
         compact?,
         deadline,
         opts
       ) do
    run_shell_fallback(
      command,
      canonical_cwd,
      context,
      timeout_ms,
      max_output_bytes,
      compact?,
      deadline,
      opts
    )
  end

  defp run_shell_fallback(
         command,
         canonical_cwd,
         context,
         timeout_ms,
         max_output_bytes,
         compact?,
         deadline,
         opts
       ) do
    remaining = Clock.remaining(context.clock, deadline)

    if remaining <= 0 do
      {:error, :timeout}
    else
      effective_timeout = min(timeout_ms, max(remaining - 500, 100))

      if use_pwsh_session?() do
        session_key = Keyword.get(opts, :session_key, {canonical_cwd, context.actor.id})
        session_max = if max_output_bytes == 0, do: 1_048_576, else: max(max_output_bytes, 65_536)

        case PwshSession.exec(session_key, command, canonical_cwd, effective_timeout, session_max) do
          {:ok, res} ->
            {:ok,
             format_output(
               res["output"] || "",
               res["exit_code"],
               canonical_cwd,
               max_output_bytes,
               compact?,
               context,
               :session
             )}

          {:error, %{"error" => _} = structured_err} ->
            {:error, structured_err}

          {:error, reason} ->
            {:error, {:process_start_failed, reason}}
        end
      else
        {program, args} = resolve_unix_or_win_shell(command)
        shell_max = if max_output_bytes == 0, do: 1_048_576, else: max(max_output_bytes, 65_536)

        case Shell.call(
               %{
                 "command" => program,
                 "args" => args,
                 "cwd" => canonical_cwd,
                 "timeout_ms" => effective_timeout,
                 "max_output_bytes" => shell_max,
                 "output_mode" => if(compact?, do: "digest", else: "head_tail")
               },
               context,
               deadline
             ) do
          {:ok, res} ->
            raw_out = (res["stdout"] || "") <> (res["stderr"] || "")

            {:ok,
             format_output(
               raw_out,
               res["exit_code"],
               canonical_cwd,
               max_output_bytes,
               compact?,
               context,
               :shell
             )}

          {:error, _} = err ->
            err
        end
      end
    end
  end

  defp use_pwsh_session? do
    match?({:win32, _}, :os.type()) and
      System.get_env("AB_DOCKER_CONTAINER") in [nil, ""] and
      Application.get_env(:ab_tools, :pwsh_session_enabled, true) and
      Process.whereis(AB.Tools.SessionSupervisor) != nil
  end

  defp resolve_unix_or_win_shell(command) do
    if match?({:win32, _}, :os.type()) do
      case Executable.resolve("pwsh") do
        {:ok, %Executable{path: p}} ->
          {p, ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command]}

        _ ->
          {"powershell.exe", ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command]}
      end
    else
      case Executable.resolve("bash") do
        {:ok, %Executable{path: p}} -> {p, ["-lc", command]}
        _ -> {"sh", ["-c", command]}
      end
    end
  end

  # --- Output Formatting & Redaction ---

  defp format_output(
         raw_output,
         exit_code,
         canonical_cwd,
         max_output_bytes,
         compact?,
         context,
         tier
       ) do
    redacted = Redact.redact_string(raw_output || "", context)
    bytes_read = byte_size(redacted)

    {final_output, truncated?} =
      cond do
        compact? and max_output_bytes > 0 ->
          Digest.condense(redacted, max_output_bytes)

        max_output_bytes > 0 and bytes_read > max_output_bytes ->
          {head_tail_slice(redacted, max_output_bytes), true}

        true ->
          {redacted, false}
      end

    %{
      "exit_code" => exit_code,
      "output" => final_output,
      "truncated" => truncated?,
      "bytes_read" => bytes_read,
      "bytes_returned" => byte_size(final_output),
      "cwd" => canonical_cwd,
      "tier" => Atom.to_string(tier)
    }
  end

  defp head_tail_slice(bin, max_bytes) when max_bytes <= 64 do
    binary_part(bin, 0, min(byte_size(bin), max_bytes))
  end

  defp head_tail_slice(bin, max_bytes) do
    marker = "\n... [truncated #{byte_size(bin) - max_bytes} bytes] ...\n"
    avail = max(max_bytes - byte_size(marker), 16)
    head_len = div(avail, 2)
    tail_len = avail - head_len
    head = binary_part(bin, 0, head_len) |> trim_utf8_end()
    tail = binary_part(bin, byte_size(bin) - tail_len, tail_len) |> trim_utf8_start()
    head <> marker <> tail
  end

  defp trim_utf8_end(bin) do
    if String.valid?(bin) or byte_size(bin) == 0,
      do: bin,
      else: trim_utf8_end(binary_part(bin, 0, byte_size(bin) - 1))
  end

  defp trim_utf8_start(bin) do
    if String.valid?(bin) or byte_size(bin) == 0,
      do: bin,
      else: trim_utf8_start(binary_part(bin, 1, byte_size(bin) - 1))
  end

  # --- Batch DAG Execution ---

  defp normalize_batch_jobs(raw_jobs, default_cwd, default_timeout_ms) do
    raw_jobs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn
      {cmd, idx}, {:ok, acc} when is_binary(cmd) ->
        job = %{
          id: "job_#{idx}",
          cmd: cmd,
          cwd: default_cwd,
          timeout_ms: default_timeout_ms,
          after: [],
          after_any: []
        }

        {:cont, {:ok, [job | acc]}}

      {%{"cmd" => cmd} = m, idx}, {:ok, acc} when is_binary(cmd) ->
        job = %{
          id: Map.get(m, "id") || "job_#{idx}",
          cmd: cmd,
          cwd: Map.get(m, "cwd") || default_cwd,
          timeout_ms: Map.get(m, "timeout_ms") || default_timeout_ms,
          after: Map.get(m, "after") || [],
          after_any: Map.get(m, "after_any") || []
        }

        {:cont, {:ok, [job | acc]}}

      _, _ ->
        {:halt, {:error, :invalid_batch_job}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp validate_dag(jobs) do
    ids = MapSet.new(jobs, & &1.id)

    cond do
      MapSet.size(ids) != length(jobs) ->
        {:error, :duplicate_job_id}

      Enum.any?(jobs, fn j ->
        Enum.any?(j.after ++ j.after_any, fn dep -> not MapSet.member?(ids, dep) end)
      end) ->
        {:error, :unknown_job_dependency}

      has_cycle?(jobs) ->
        {:error, :cyclic_job_dag}

      true ->
        :ok
    end
  end

  defp has_cycle?(jobs) do
    deps_map = Map.new(jobs, fn j -> {j.id, j.after ++ j.after_any} end)
    kahn_remaining(deps_map, MapSet.new()) != 0
  end

  defp kahn_remaining(deps_map, done) do
    ready =
      deps_map
      |> Enum.filter(fn {id, deps} ->
        not MapSet.member?(done, id) and Enum.all?(deps, &MapSet.member?(done, &1))
      end)
      |> Enum.map(&elem(&1, 0))

    if ready == [] do
      map_size(deps_map) - MapSet.size(done)
    else
      kahn_remaining(deps_map, Enum.reduce(ready, done, &MapSet.put(&2, &1)))
    end
  end

  defp execute_dag(jobs, done, context, max_concurrency, fail_fast?, compact?, opts) do
    pending = Enum.reject(jobs, &Map.has_key?(done, &1.id))

    if pending == [] do
      done
    else
      any_failed? = Enum.any?(Map.values(done), fn r -> r["exit_code"] != 0 end)

      if fail_fast? and any_failed? do
        Enum.reduce(pending, done, fn j, acc ->
          Map.put(acc, j.id, %{
            "id" => j.id,
            "cmd" => j.cmd,
            "exit_code" => -1,
            "output" => "",
            "skipped" => true,
            "reason" => "fail_fast"
          })
        end)
      else
        {ready, blocked} =
          Enum.split_with(pending, fn j ->
            Enum.all?(j.after ++ j.after_any, &Map.has_key?(done, &1))
          end)

        {runnable, dep_failed} =
          Enum.split_with(ready, fn j ->
            Enum.all?(j.after, fn dep -> done[dep]["exit_code"] == 0 end)
          end)

        done_with_skipped =
          Enum.reduce(dep_failed, done, fn j, acc ->
            Map.put(acc, j.id, %{
              "id" => j.id,
              "cmd" => j.cmd,
              "exit_code" => -1,
              "output" => "",
              "skipped" => true,
              "reason" => "dependency_failed"
            })
          end)

        if runnable == [] do
          if blocked == [] do
            done_with_skipped
          else
            execute_dag(
              jobs,
              done_with_skipped,
              context,
              max_concurrency,
              fail_fast?,
              compact?,
              opts
            )
          end
        else
          wave_results =
            runnable
            |> Task.async_stream(
              fn j ->
                expanded_cmd = expand_job_outputs(j.cmd, done_with_skipped)

                job_opts =
                  opts
                  |> Keyword.put(:timeout_ms, j.timeout_ms)
                  |> Keyword.put(:compact, compact?)
                  |> Keyword.put(:max_output_bytes, 65_536)

                res =
                  case run(expanded_cmd, j.cwd, context, job_opts) do
                    {:ok, r} ->
                      Map.merge(r, %{"id" => j.id, "cmd" => j.cmd})

                    {:error, reason} ->
                      %{
                        "id" => j.id,
                        "cmd" => j.cmd,
                        "exit_code" => -1,
                        "output" => "error: #{inspect(reason)}",
                        "error" => inspect(reason)
                      }
                  end

                {j.id, res}
              end,
              max_concurrency: max_concurrency,
              ordered: false,
              timeout: :infinity
            )
            |> Enum.reduce(done_with_skipped, fn
              {:ok, {id, res}}, acc -> Map.put(acc, id, res)
              {:exit, _reason}, acc -> acc
            end)

          execute_dag(jobs, wave_results, context, max_concurrency, fail_fast?, compact?, opts)
        end
      end
    end
  end

  defp expand_job_outputs(cmd, done) do
    if String.contains?(cmd, "$OUT_") do
      Enum.reduce(done, cmd, fn {id, res}, acc ->
        val = String.trim(res["output"] || "")
        String.replace(acc, "$OUT_" <> id, val)
      end)
    else
      cmd
    end
  end

  # --- Pure-Elixir POSIX Heredoc Fast Path (Cross-OS, Line-Ending Preserving) ---

  @heredoc_re_a ~r/\A\s*cat\s+<<(-?)\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2\s*(>>?)\s*(.+?)\s*\z/
  @heredoc_re_b ~r/\A\s*cat\s+(>>?)\s*(.+?)\s+<<(-?)\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\4\s*\z/

  defp try_heredoc(command, canonical_cwd, %Context{} = context) do
    normalized = String.replace(command, "\r\n", "\n")

    case String.split(normalized, "\n", parts: 2) do
      [header, rest] ->
        with {:ok, strip_tabs?, delim, op, target_path} <- parse_heredoc_header(header),
             {:ok, body} <- extract_heredoc_body(rest, delim, strip_tabs?),
             target = target_path |> unquote_target() |> Parser.normalize_path(),
             {:ok, canonical_target} <- resolve_heredoc_target(target, canonical_cwd, context),
             :ok <- File.mkdir_p(Path.dirname(canonical_target)) do
          final_bytes =
            case op do
              ">>" ->
                existing =
                  case File.read(canonical_target) do
                    {:ok, b} -> b
                    {:error, _} -> ""
                  end

                preserve_heredoc_eol(canonical_target, existing <> body)

              ">" ->
                preserve_heredoc_eol(canonical_target, body)
            end

          case AB.Platform.Files.write(canonical_target, final_bytes) do
            {:ok, _} ->
              AB.Tools.FileCache.invalidate(canonical_target)

              {:ok,
               %{
                 "exit_code" => 0,
                 "output" => "",
                 "truncated" => false,
                 "bytes_read" => 0,
                 "bytes_returned" => 0,
                 "cwd" => canonical_cwd,
                 "tier" => "builtin"
               }}

            {:error, reason} ->
              {:error, reason}
          end
        else
          :fallback -> :fallback
          {:error, _} = err -> err
        end

      _ ->
        :fallback
    end
  end

  defp parse_heredoc_header(header) do
    cond do
      match = Regex.run(@heredoc_re_a, header) ->
        [_, dash, _quote, delim, op, target] = match
        {:ok, dash == "-", delim, op, target}

      match = Regex.run(@heredoc_re_b, header) ->
        [_, op, target, dash, _quote, delim] = match
        {:ok, dash == "-", delim, op, target}

      true ->
        :fallback
    end
  end

  defp extract_heredoc_body(rest, delim, strip_tabs?) do
    lines = String.split(rest, "\n")

    case find_heredoc_end(lines, delim, strip_tabs?, []) do
      {:ok, body_lines, trailing} ->
        if Enum.all?(trailing, &(String.trim(&1) == "")) do
          body =
            if body_lines == [] do
              ""
            else
              Enum.join(body_lines, "\n") <> "\n"
            end

          {:ok, body}
        else
          :fallback
        end

      :not_found ->
        :fallback
    end
  end

  defp find_heredoc_end([], _delim, _strip_tabs?, _acc), do: :not_found

  defp find_heredoc_end([line | rest], delim, strip_tabs?, acc) do
    candidate = if strip_tabs?, do: String.trim_leading(line, "\t"), else: line

    if candidate == delim do
      {:ok, Enum.reverse(acc), rest}
    else
      find_heredoc_end(rest, delim, strip_tabs?, [candidate | acc])
    end
  end

  defp resolve_heredoc_target(target, canonical_cwd, %Context{} = context) do
    candidate =
      if Path.type(target) == :absolute,
        do: target,
        else: Path.join(canonical_cwd, target)

    with {:ok, normalized_root} <- AB.Platform.Path.normalize(context.worktree),
         {:ok, normalized_candidate} <- AB.Platform.Path.normalize(candidate),
         {:ok, true} <- AB.Platform.Path.within?(normalized_root, normalized_candidate) do
      {:ok, normalized_candidate}
    else
      {:ok, false} -> {:error, :outside_root}
      {:error, _} = err -> err
    end
  end

  defp unquote_target(raw) do
    trimmed = String.trim(raw)

    cond do
      byte_size(trimmed) >= 2 and String.starts_with?(trimmed, "'") and
          String.ends_with?(trimmed, "'") ->
        binary_part(trimmed, 1, byte_size(trimmed) - 2)

      byte_size(trimmed) >= 2 and String.starts_with?(trimmed, "\"") and
          String.ends_with?(trimmed, "\"") ->
        binary_part(trimmed, 1, byte_size(trimmed) - 2)

      true ->
        trimmed
    end
  end

  defp preserve_heredoc_eol(path, content) do
    case File.read(path) do
      {:ok, existing} ->
        eol = AB.Tools.Native.Lines.detect_line_ending(existing)
        lf = String.replace(content, "\r\n", "\n")
        if eol == :crlf, do: String.replace(lf, "\n", "\r\n"), else: lf

      {:error, _} ->
        String.replace(content, "\r\n", "\n")
    end
  end

  defp apply_batch_budget(results, 0), do: {results, false}

  defp apply_batch_budget(results, max_bytes) when max_bytes > 0 do
    total = Enum.reduce(results, 0, fn r, acc -> acc + byte_size(r["output"] || "") end)

    if total <= max_bytes do
      {results, false}
    else
      per_job = max(div(max_bytes, max(length(results), 1)), 256)

      trimmed =
        Enum.map(results, fn r ->
          out = r["output"] || ""

          if byte_size(out) > per_job do
            {condensed, _} = Digest.condense(out, per_job)
            Map.merge(r, %{"output" => condensed, "truncated" => true})
          else
            r
          end
        end)

      {trimmed, true}
    end
  end
end
