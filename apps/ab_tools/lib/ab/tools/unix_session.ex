defmodule AB.Tools.UnixSession do
  @moduledoc """
  Supervised persistent `bash` (falling back to `sh`) session for
  `AB.Tools.Elish` on Linux and macOS.

  Keeps a single warm shell process alive per agent worktree/actor under
  `AB.Tools.SessionSupervisor` (registered in `AB.Tools.SessionRegistry`).
  Each command executes inside a subshell `( eval "$__ab_cmd" ) </dev/null 2>&1`
  framed by a per-command 32-hex nonce sentinel (`__AB_EXIT_<nonce>_<code>__`),
  reducing trivial command latency from ~900 ms (`process.sh` guardian spawn)
  to ~2-5 ms while isolating `cd`, `exit`, `set -e`, and shell variables
  between commands.

  Starts the shell with a clean allowlisted environment (preserving `PATH`,
  `VIRTUAL_ENV`, and toolchain caches while stripping all secrets, proxies, and
  `GIT_*`/`LD_*` overrides) and kills the session process group on timeout,
  output-limit overflow, or teardown.
  """

  @behaviour :gen_statem

  alias AB.Platform.Executable
  alias AB.Tools.{ShellHygiene, StallWatchdog}

  @boot_timeout_ms 10_000
  @idle_timeout_ms 300_000
  @max_heap_words 16_000_000
  @hard_output_limit 1024 * 1024

  @clean_env_allowlist MapSet.new([
                         "path",
                         "home",
                         "user",
                         "logname",
                         "shell",
                         "lang",
                         "lc_all",
                         "lc_ctype",
                         "tmpdir",
                         "temp",
                         "tmp",
                         "xdg_cache_home",
                         "xdg_config_home",
                         "xdg_data_home",
                         "virtual_env",
                         "conda_prefix",
                         "pythonpath",
                         "uv_cache_dir",
                         "pip_cache_dir",
                         "cargo_home",
                         "rustup_home",
                         "gopath",
                         "gomodcache",
                         "gocache",
                         "goroot",
                         "node_path",
                         "npm_config_cache",
                         "pnpm_home",
                         "mix_home",
                         "hex_home",
                         "java_home",
                         "maven_home",
                         "gradle_user_home",
                         "dotnet_root"
                       ])

  @harness_default_env ShellHygiene.default_env()

  @local_bin_subdirs [
    [".venv", "bin"],
    ["venv", "bin"],
    ["node_modules", ".bin"]
  ]

  @bootstrap_script """
  printf '__AB_UNIX_READY__ %s\\n' "$$"
  while IFS= read -r __ab_hdr; do
    case "$__ab_hdr" in
      __AB_RUN__\\ *)
        __ab_nonce=${__ab_hdr#__AB_RUN__ }
        IFS= read -r __ab_cwd || break
        __ab_cmd=""
        while IFS= read -r __ab_line; do
          if [ "$__ab_line" = "__AB_END_${__ab_nonce}__" ]; then
            break
          fi
          __ab_cmd="${__ab_cmd}${__ab_line}
  "
        done
        if cd -- "$__ab_cwd" 2>/dev/null; then
          ( eval "$__ab_cmd" ) </dev/null 2>&1
          __ab_ec=$?
        else
          printf 'cd: cannot access %s\\n' "$__ab_cwd"
          __ab_ec=1
        fi
        printf '\\n__AB_EXIT_%s_%s__\\n' "$__ab_nonce" "$__ab_ec"
        ;;
    esac
  done
  """

  @doc "Child spec for `DynamicSupervisor`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 2_000
    }
  end

  @doc "Starts a supervised persistent Unix shell session."
  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    name = {:via, Registry, {AB.Tools.SessionRegistry, {:unix_session, key}}}
    :gen_statem.start_link(name, __MODULE__, opts, [])
  end

  @doc """
  Executes `command` in `cwd` using a persistent Unix shell session for `key`.
  Lazily starts the session under `AB.Tools.SessionSupervisor` if not running.
  """
  @spec exec(term(), String.t(), String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def exec(key, command, cwd, timeout_ms, max_output_bytes, opts \\ [])
      when is_binary(command) and is_binary(cwd) and is_integer(timeout_ms) and timeout_ms > 0 and
             is_list(opts) do
    if String.contains?(cwd, ["\n", "\r", <<0>>]) do
      {:error, :invalid_cwd}
    else
      with {:ok, pid} <- ensure_session(key, cwd) do
        call_timeout = timeout_ms + @boot_timeout_ms + 2_000

        try do
          :gen_statem.call(
            pid,
            {:exec, command, cwd, timeout_ms, max_output_bytes, opts},
            call_timeout
          )
        catch
          :exit, {:timeout, _} ->
            _ = stop_session(pid)
            {:error, :timeout}

          :exit, reason ->
            {:error, {:session_exited, reason}}
        end
      end
    end
  end

  @doc "Stops a running session for `key` if present."
  @spec stop(term()) :: :ok
  def stop(key) do
    case Registry.lookup(AB.Tools.SessionRegistry, {:unix_session, key}) do
      [{pid, _}] -> stop_session(pid)
      [] -> :ok
    end
  end

  defp ensure_session(key, worktree) do
    case Registry.lookup(AB.Tools.SessionRegistry, {:unix_session, key}) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(
               AB.Tools.SessionSupervisor,
               {__MODULE__, key: key, worktree: worktree}
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp stop_session(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      :gen_statem.stop(pid, :normal, 2_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @impl :gen_statem
  def callback_mode, do: :handle_event_function

  @impl :gen_statem
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    key = Keyword.fetch!(opts, :key)
    worktree = Keyword.get(opts, :worktree)
    Process.set_label({:ab_unix_session, key})
    Logger.metadata(component: :unix_session)

    data = %{
      key: key,
      worktree: worktree,
      port: nil,
      os_pid: nil,
      shell_pid: nil,
      setsid?: false,
      boot_buf: "",
      pending_call: nil,
      current: nil
    }

    {:ok, :idle, data, [{{:timeout, :idle}, @idle_timeout_ms, :expired}]}
  end

  @impl :gen_statem
  def handle_event({:timeout, :idle}, :expired, :idle, data) do
    {:stop, :normal, close_port(data)}
  end

  def handle_event(
        {:call, from},
        {:exec, command, cwd, timeout_ms, max_output_bytes, opts},
        :idle,
        %{port: nil} = data
      ) do
    case open_unix_port(data.worktree) do
      {:ok, port, os_pid, setsid?} ->
        Port.command(port, @bootstrap_script <> "\n")

        next = %{
          data
          | port: port,
            os_pid: os_pid,
            shell_pid: nil,
            setsid?: setsid?,
            boot_buf: "",
            pending_call: {from, command, cwd, timeout_ms, max_output_bytes, opts}
        }

        {:next_state, :booting, next,
         [
           {{:timeout, :idle}, :cancel},
           {{:timeout, :boot}, @boot_timeout_ms, :expired}
         ]}

      {:error, reason} ->
        {:keep_state, data, [{:reply, from, {:error, reason}}]}
    end
  end

  def handle_event(
        {:call, from},
        {:exec, command, cwd, timeout_ms, max_output_bytes, opts},
        :idle,
        data
      ) do
    dispatch_command(from, command, cwd, timeout_ms, max_output_bytes, opts, data)
  end

  def handle_event({:call, _from}, {:exec, _, _, _, _, _}, state, _data)
      when state in [:booting, :running] do
    {:keep_state_and_data, [:postpone]}
  end

  def handle_event(:info, {port, {:data, chunk}}, :booting, %{port: port} = data) do
    buf = data.boot_buf <> chunk

    case Regex.run(~r/__AB_UNIX_READY__ (\d+)\n/, buf) do
      [_, pid_str] ->
        {from, command, cwd, timeout_ms, max_output_bytes, opts} = data.pending_call
        shell_pid = String.to_integer(pid_str)
        next = %{data | shell_pid: shell_pid, boot_buf: "", pending_call: nil}

        dispatch_command(from, command, cwd, timeout_ms, max_output_bytes, opts, next, [
          {{:timeout, :boot}, :cancel}
        ])

      nil ->
        if byte_size(buf) > 32_768 do
          {from, _, _, _, _, _} = data.pending_call
          next = close_port(%{data | boot_buf: "", pending_call: nil})

          {:next_state, :idle, next,
           [
             {{:timeout, :boot}, :cancel},
             {{:timeout, :idle}, @idle_timeout_ms, :expired},
             {:reply, from, {:error, :boot_failed}}
           ]}
        else
          {:keep_state, %{data | boot_buf: buf}}
        end
    end
  end

  def handle_event({:timeout, :boot}, :expired, :booting, data) do
    {from, _, _, _, _, _} = data.pending_call
    next = close_port(%{data | boot_buf: "", pending_call: nil})

    {:next_state, :idle, next,
     [
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, from, {:error, :boot_timeout}}
     ]}
  end

  def handle_event(:info, {port, {:exit_status, _code}}, :booting, %{port: port} = data) do
    {from, _, _, _, _, _} = data.pending_call
    next = %{data | port: nil, os_pid: nil, boot_buf: "", pending_call: nil}

    {:next_state, :idle, next,
     [
       {{:timeout, :boot}, :cancel},
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, from, {:error, :boot_failed}}
     ]}
  end

  def handle_event(:info, {port, {:data, chunk}}, :running, %{port: port, current: cur} = data) do
    StallWatchdog.report_output(cur.watchdog_pid, chunk)
    combined = cur.tail <> chunk
    marker = cur.marker_prefix

    case extract_exit(combined, marker) do
      {:done, before_marker, exit_code} ->
        if is_function(cur.on_output, 1) do
          unstreamed =
            unstreamed_suffix(
              cur.total_bytes + byte_size(before_marker),
              cur.streamed_bytes,
              before_marker
            )

          if byte_size(unstreamed) > 0, do: cur.on_output.(unstreamed)
        end

        {chunks, _kept, truncated?} =
          append_bounded(cur.chunks, cur.kept, before_marker, cur.buffer_limit, cur.truncated?)

        total_bytes = cur.total_bytes + byte_size(before_marker)
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary() |> trim_synthetic_newline()
        dur_ms = max(System.monotonic_time(:millisecond) - cur.started_ms, 0)

        :telemetry.execute(
          [:ab, :tools, :unix_session, :run],
          %{duration_ms: dur_ms, bytes_read: total_bytes},
          %{exit_code: exit_code, truncated: truncated?}
        )

        reply =
          {:ok,
           %{
             "exit_code" => exit_code,
             "output" => output,
             "truncated" => truncated?,
             "bytes_read" => total_bytes,
             "cwd" => cur.cwd
           }}

        StallWatchdog.stop(cur.watchdog_pid)
        next = %{data | current: nil}

        {:next_state, :idle, next,
         [
           {{:timeout, :cmd}, :cancel},
           {{:timeout, :idle}, @idle_timeout_ms, :expired},
           {:reply, cur.from, reply}
         ]}

      :more ->
        keep_tail = min(byte_size(combined), byte_size(marker) + 32)
        emit_len = byte_size(combined) - keep_tail

        {emit_part, next_tail} =
          if emit_len > 0 do
            {binary_part(combined, 0, emit_len), binary_part(combined, emit_len, keep_tail)}
          else
            {"", combined}
          end

        next_streamed =
          if is_function(cur.on_output, 1) and not String.contains?(chunk, "__AB_EXIT_") and
               byte_size(chunk) > 0 do
            cur.on_output.(chunk)
            cur.streamed_bytes + byte_size(chunk)
          else
            cur.streamed_bytes
          end

        {chunks, kept, truncated?} =
          append_bounded(cur.chunks, cur.kept, emit_part, cur.buffer_limit, cur.truncated?)

        next_total = cur.total_bytes + byte_size(emit_part)

        if next_total > @hard_output_limit do
          StallWatchdog.stop(cur.watchdog_pid)
          output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
          next = close_port(%{data | current: nil})

          {:next_state, :idle, next,
           [
             {{:timeout, :cmd}, :cancel},
             {{:timeout, :idle}, @idle_timeout_ms, :expired},
             {:reply, cur.from,
              {:error,
               %{
                 "error" => "output_limit_exceeded",
                 "cleanup_confirmed" => true,
                 "output" => output,
                 "truncated" => true,
                 "bytes_read" => next_total,
                 "cwd" => cur.cwd
               }}}
           ]}
        else
          next_cur = %{
            cur
            | chunks: chunks,
              kept: kept,
              total_bytes: next_total,
              truncated?: truncated?,
              tail: next_tail,
              streamed_bytes: next_streamed
          }

          {:keep_state, %{data | current: next_cur}}
        end
    end
  end

  def handle_event({:timeout, :cmd}, :expired, :running, %{current: cur} = data) do
    StallWatchdog.stop(cur.watchdog_pid)

    {chunks, _kept, truncated?} =
      append_bounded(cur.chunks, cur.kept, cur.tail, cur.buffer_limit, cur.truncated?)

    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    total_bytes = cur.total_bytes + byte_size(cur.tail)
    next = close_port(%{data | current: nil})

    {:next_state, :idle, next,
     [
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, cur.from,
        {:error,
         %{
           "error" => "command_timeout",
           "timeout_ms" => cur.timeout_ms,
           "cleanup_confirmed" => true,
           "output" => output,
           "truncated" => truncated?,
           "bytes_read" => total_bytes,
           "cwd" => cur.cwd
         }}}
     ]}
  end

  def handle_event(
        :info,
        {:stall_detected, ref, info},
        :running,
        %{current: %{watchdog_ref: ref} = cur} = data
      ) do
    {chunks, _kept, truncated?} =
      append_bounded(cur.chunks, cur.kept, cur.tail, cur.buffer_limit, cur.truncated?)

    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    total_bytes = cur.total_bytes + byte_size(cur.tail)
    next = close_port(%{data | current: nil})

    {:next_state, :idle, next,
     [
       {{:timeout, :cmd}, :cancel},
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, cur.from,
        {:error,
         {:stalled,
          Map.merge(info, %{
            output: output,
            truncated: truncated?,
            bytes_read: total_bytes,
            cwd: cur.cwd,
            cleanup_confirmed: true
          })}}}
     ]}
  end

  def handle_event(
        :info,
        {port, {:exit_status, _code}},
        :running,
        %{port: port, current: cur} = data
      ) do
    StallWatchdog.stop(cur.watchdog_pid)

    {chunks, _kept, truncated?} =
      append_bounded(cur.chunks, cur.kept, cur.tail, cur.buffer_limit, cur.truncated?)

    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    next = %{data | port: nil, os_pid: nil, current: nil}

    {:next_state, :idle, next,
     [
       {{:timeout, :cmd}, :cancel},
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, cur.from,
        {:error,
         %{
           "error" => "session_died",
           "cleanup_confirmed" => true,
           "output" => output,
           "truncated" => truncated?,
           "bytes_read" => cur.total_bytes + byte_size(cur.tail),
           "cwd" => cur.cwd
         }}}
     ]}
  end

  def handle_event(:info, {port, {:exit_status, _code}}, :idle, %{port: port} = data) do
    {:keep_state, %{data | port: nil, os_pid: nil}}
  end

  def handle_event(:info, {port, {:data, _chunk}}, :idle, %{port: port} = data) do
    {:keep_state, data}
  end

  def handle_event(:info, {:EXIT, port, _reason}, state, %{port: port} = data) do
    case state do
      :booting when not is_nil(data.pending_call) ->
        {from, _, _, _, _, _} = data.pending_call
        next = %{data | port: nil, os_pid: nil, boot_buf: "", pending_call: nil}

        {:next_state, :idle, next,
         [
           {{:timeout, :boot}, :cancel},
           {{:timeout, :idle}, @idle_timeout_ms, :expired},
           {:reply, from, {:error, :boot_failed}}
         ]}

      :running when not is_nil(data.current) ->
        cur = data.current
        StallWatchdog.stop(cur.watchdog_pid)
        next = %{data | port: nil, os_pid: nil, current: nil}

        {:next_state, :idle, next,
         [
           {{:timeout, :cmd}, :cancel},
           {{:timeout, :idle}, @idle_timeout_ms, :expired},
           {:reply, cur.from, {:error, :session_died}}
         ]}

      _ ->
        {:keep_state, %{data | port: nil, os_pid: nil}}
    end
  end

  def handle_event(:info, _other, _state, data) do
    {:keep_state, data}
  end

  @impl :gen_statem
  def terminate(_reason, _state, data) do
    if is_map(data.current), do: StallWatchdog.stop(data.current.watchdog_pid)
    _ = close_port(data)
    :ok
  end

  # --- Dispatch & Framing ---

  defp dispatch_command(
         from,
         command,
         cwd,
         timeout_ms,
         max_output_bytes,
         opts,
         data,
         extra_actions \\ []
       ) do
    nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    normalized_cmd = String.replace(command, "\r\n", "\n")

    payload = [
      "__AB_RUN__ ",
      nonce,
      "\n",
      cwd,
      "\n",
      normalized_cmd,
      if(String.ends_with?(normalized_cmd, "\n"), do: "", else: "\n"),
      "__AB_END_",
      nonce,
      "__\n"
    ]

    Port.command(data.port, payload)

    buffer_limit = min(max(max_output_bytes * 2, max_output_bytes + 32_768), @hard_output_limit)
    {watchdog_pid, watchdog_ref} = maybe_start_watchdog(data, command, opts)

    current = %{
      from: from,
      cwd: cwd,
      timeout_ms: timeout_ms,
      buffer_limit: buffer_limit,
      marker_prefix: "__AB_EXIT_" <> nonce <> "_",
      started_ms: System.monotonic_time(:millisecond),
      chunks: [],
      kept: 0,
      total_bytes: 0,
      truncated?: false,
      tail: "",
      watchdog_pid: watchdog_pid,
      watchdog_ref: watchdog_ref,
      on_output: Keyword.get(opts, :on_output),
      streamed_bytes: 0
    }

    actions =
      extra_actions ++
        [
          {{:timeout, :idle}, :cancel},
          {{:timeout, :cmd}, timeout_ms, :expired}
        ]

    {:next_state, :running, %{data | current: current}, actions}
  end

  defp maybe_start_watchdog(data, command, opts) do
    default_grace = if match?({:unix, :linux}, :os.type()), do: 120_000, else: nil
    grace_ms = Keyword.get(opts, :stall_timeout_ms, default_grace)

    if is_integer(grace_ms) and grace_ms > 0 do
      wd_opts =
        [
          owner: self(),
          os_pid: data.shell_pid || data.os_pid,
          grace_ms: grace_ms,
          command: String.slice(command, 0, 80)
        ] ++
          if(Keyword.has_key?(opts, :stall_probe),
            do: [probe: Keyword.fetch!(opts, :stall_probe)],
            else: []
          )

      case StallWatchdog.start(wd_opts) do
        {:ok, pid, ref} -> {pid, ref}
        _ -> {nil, nil}
      end
    else
      {nil, nil}
    end
  end

  defp unstreamed_suffix(total_now, streamed_so_far, before_marker) do
    missing = total_now - streamed_so_far

    cond do
      missing <= 0 -> ""
      missing >= byte_size(before_marker) -> before_marker
      true -> binary_part(before_marker, byte_size(before_marker) - missing, missing)
    end
  end

  defp extract_exit(binary, marker_prefix) do
    case :binary.match(binary, marker_prefix) do
      {pos, len} ->
        after_prefix = binary_part(binary, pos + len, byte_size(binary) - pos - len)

        case :binary.match(after_prefix, "__\n") do
          {end_pos, _} ->
            code_str = binary_part(after_prefix, 0, end_pos)

            case Integer.parse(code_str) do
              {code, ""} ->
                {:done, binary_part(binary, 0, pos), code}

              _ ->
                :more
            end

          :nomatch ->
            :more
        end

      :nomatch ->
        :more
    end
  end

  defp trim_synthetic_newline(output) do
    if String.ends_with?(output, "\n") do
      binary_part(output, 0, byte_size(output) - 1)
    else
      output
    end
  end

  defp append_bounded(chunks, kept, "", _limit, truncated?), do: {chunks, kept, truncated?}

  defp append_bounded(chunks, kept, chunk, limit, truncated?) do
    size = byte_size(chunk)

    cond do
      kept >= limit ->
        {chunks, kept, true}

      kept + size <= limit ->
        {[chunk | chunks], kept + size, truncated?}

      true ->
        take = limit - kept
        {[binary_part(chunk, 0, take) | chunks], limit, true}
    end
  end

  # --- Port Lifecycle & Clean Environment ---

  defp open_unix_port(worktree) do
    {exe, args, setsid?} = resolve_shell_spawn()
    env = build_clean_env(worktree)

    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:args, args},
      {:env, env}
    ]

    port_opts =
      if is_binary(worktree) and File.dir?(worktree) do
        [{:cd, String.to_charlist(worktree)} | port_opts]
      else
        port_opts
      end

    try do
      port = Port.open({:spawn_executable, String.to_charlist(exe)}, port_opts)

      os_pid =
        case Port.info(port, :os_pid) do
          {:os_pid, pid} when is_integer(pid) -> pid
          _ -> nil
        end

      {:ok, port, os_pid, setsid?}
    rescue
      error -> {:error, {:port_open_failed, error}}
    end
  end

  defp resolve_shell_spawn do
    {shell_path, shell_args} =
      case Executable.resolve("bash") do
        {:ok, %Executable{path: p}} -> {p, ["--noprofile", "--norc"]}
        _ -> {"/bin/sh", []}
      end

    # Use setsid when available so the shell is its own process-group leader
    # and kill -TERM -- -<pgid> reaps the entire descendant tree on timeout.
    case Executable.resolve("setsid") do
      {:ok, %Executable{path: setsid_path}} ->
        {setsid_path, [shell_path | shell_args], true}

      _ ->
        {shell_path, shell_args, false}
    end
  end

  defp build_clean_env(worktree) do
    inherited = System.get_env()

    unsets =
      inherited
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(@clean_env_allowlist, String.downcase(&1)))
      |> Enum.map(fn k -> {String.to_charlist(k), false} end)

    allowed =
      inherited
      |> Enum.filter(fn {k, _} -> MapSet.member?(@clean_env_allowlist, String.downcase(k)) end)
      |> Map.new()

    allowed =
      case prepend_local_bins(Map.get(allowed, "PATH", ""), worktree) do
        "" -> allowed
        new_path -> Map.put(allowed, "PATH", new_path)
      end

    final =
      Enum.reduce(@harness_default_env, allowed, fn {k, v}, acc ->
        Map.put(acc, k, v)
      end)

    sets = Enum.map(final, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    unsets ++ sets
  end

  defp prepend_local_bins(current_path, worktree) when is_binary(worktree) and worktree != "" do
    local_bins =
      @local_bin_subdirs
      |> Enum.map(&Path.join([worktree | &1]))
      |> Enum.filter(&File.dir?/1)

    case local_bins do
      [] -> current_path
      dirs -> Enum.join(dirs ++ if(current_path == "", do: [], else: [current_path]), ":")
    end
  end

  defp prepend_local_bins(current_path, _), do: current_path

  defp close_port(%{port: nil} = data), do: data

  defp close_port(%{port: port, os_pid: os_pid, shell_pid: shell_pid, setsid?: setsid?} = data) do
    target_pid = shell_pid || os_pid

    if is_integer(target_pid) do
      kill_process_group(target_pid, setsid?)
    end

    if Port.info(port) != nil do
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end

    %{data | port: nil, os_pid: nil, shell_pid: nil, setsid?: false}
  end

  defp kill_process_group(target_pid, setsid?) do
    case Executable.resolve("kill") do
      {:ok, %Executable{path: kill_bin}} ->
        beam_pgid = read_proc_pgid("self")
        target_pgid = read_proc_pgid(Integer.to_string(target_pid))

        safe_group? =
          cond do
            is_integer(beam_pgid) and is_integer(target_pgid) ->
              target_pgid > 1 and target_pgid != beam_pgid

            true ->
              setsid? and target_pid > 1
          end

        if safe_group? do
          pgid = target_pgid || target_pid
          _ = safe_cmd(kill_bin, ["-TERM", "--", "-#{pgid}"])
          _ = safe_cmd(kill_bin, ["-KILL", "--", "-#{pgid}"])
        end

        _ = safe_cmd(kill_bin, ["-TERM", "--", "#{target_pid}"])
        _ = safe_cmd(kill_bin, ["-KILL", "--", "#{target_pid}"])
        :ok

      _ ->
        :ok
    end
  end

  defp read_proc_pgid(pid_str) do
    case File.read("/proc/#{pid_str}/stat") do
      {:ok, stat} ->
        case String.split(stat, ") ", parts: 2) do
          [_, rest] ->
            case String.split(rest, " ", trim: true) do
              [_state, _ppid, pgid_str | _] ->
                case Integer.parse(pgid_str) do
                  {pgid, ""} -> pgid
                  _ -> nil
                end

              _ ->
                nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp safe_cmd(bin, args) do
    System.cmd(bin, args, stderr_to_stdout: true)
  rescue
    _ -> {"", 1}
  end
end
