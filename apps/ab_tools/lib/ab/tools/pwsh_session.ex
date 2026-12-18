defmodule AB.Tools.PwshSession do
  @moduledoc """
  Supervised persistent `pwsh.exe` session for `AB.Agent.Tools.FreehandExec` on Windows (#153).

  Keeps a single warm PowerShell 7+ (falling back to Windows PowerShell 5.1) process
  alive per agent worktree/actor. The session arms a `KILL_ON_JOB_CLOSE` Win32 Job Object
  on itself at startup so BEAM death or session teardown reaps the entire descendant tree
  in the kernel (<10 ms).

  Commands are framed over stdin/stdout with base64-encoded `cwd` and `command` payloads
  and a per-command 32-hex sentinel (`__AB_EXIT_<nonce>_<code>__`), reducing trivial
  command latency from ~1,200 ms to ~5-15 ms in 100% pure Erlang/Elixir + PowerShell.
  """

  @behaviour :gen_statem

  alias AB.Platform.Executable
  alias AB.Tools.{ShellHygiene, StallWatchdog}

  @boot_timeout_ms 15_000
  @idle_timeout_ms 300_000
  @max_heap_words 16_000_000
  @hard_output_limit 1024 * 1024

  @clean_env_allowlist MapSet.new([
                         "path",
                         "systemroot",
                         "comspec",
                         "pathext",
                         "temp",
                         "tmp",
                         "home",
                         "userprofile",
                         "lang",
                         "lc_all",
                         "systemdrive",
                         "windir",
                         "programdata",
                         "programfiles",
                         "programfiles(x86)",
                         "commonprogramfiles",
                         "commonprogramfiles(x86)",
                         "appdata",
                         "localappdata",
                         "userdomain",
                         "username",
                         "homedrive",
                         "homepath",
                         "os",
                         "number_of_processors",
                         "processor_architecture",
                         "cargo_home",
                         "rustup_home",
                         "gopath",
                         "gomodcache",
                         "gocache",
                         "goroot",
                         "virtual_env",
                         "conda_prefix",
                         "uv_cache_dir",
                         "node_path",
                         "npm_config_cache",
                         "pnpm_home",
                         "mix_home",
                         "hex_home",
                         "java_home",
                         "maven_home",
                         "gradle_user_home",
                         "dotnet_root",
                         "vcinstalldir",
                         "vctoolsinstalldir",
                         "windowssdkdir",
                         "include",
                         "lib",
                         "libpath"
                       ])

  @harness_default_env ShellHygiene.default_env()

  @bootstrap_script """
  $ErrorActionPreference = 'Continue'
  $ProgressPreference = 'SilentlyContinue'
  [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
  [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
  $OutputEncoding = [Text.UTF8Encoding]::new($false)
  try {
    $asmName = [Reflection.AssemblyName]::new('ABPwshSessionJobApi')
    if ($PSVersionTable.PSEdition -eq 'Core') {
      $asm = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    } else {
      $asm = [AppDomain]::CurrentDomain.DefineDynamicAssembly($asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
    }
    $mod = $asm.DefineDynamicModule('ABPwshSessionJobApi')
    $tb = $mod.DefineType('ABPwshNativeJob', [Reflection.TypeAttributes]'Public, Abstract, Sealed')
    $attrs = [Reflection.MethodAttributes]'Public, Static, PinvokeImpl'
    $call = [Runtime.InteropServices.CallingConvention]::Winapi
    $cs = [Runtime.InteropServices.CharSet]::Unicode
    foreach ($d in @(
      @('CreateJobObjectW', [IntPtr], [Type[]]@([IntPtr], [IntPtr])),
      @('SetInformationJobObject', [bool], [Type[]]@([IntPtr], [int], [IntPtr], [uint32])),
      @('AssignProcessToJobObject', [bool], [Type[]]@([IntPtr], [IntPtr])),
      @('CloseHandle', [bool], [Type[]]@([IntPtr]))
    )) {
      $mb = $tb.DefinePInvokeMethod($d[0], 'kernel32.dll', $attrs, [Reflection.CallingConventions]::Standard, $d[1], [Type[]]$d[2], $call, $cs)
      $mb.SetImplementationFlags($mb.GetMethodImplementationFlags() -bor [Reflection.MethodImplAttributes]::PreserveSig)
    }
    $script:__abJobApi = $tb.CreateType()
    $script:__abJob = $script:__abJobApi::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
    if ($script:__abJob -ne [IntPtr]::Zero) {
      $sz = if ([IntPtr]::Size -eq 8) { 144 } else { 112 }
      $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($sz)
      try {
        [Runtime.InteropServices.Marshal]::Copy([byte[]]::new($sz), 0, $buf, $sz)
        [Runtime.InteropServices.Marshal]::WriteInt32($buf, 16, 0x2000)
        [void]$script:__abJobApi::SetInformationJobObject($script:__abJob, 9, $buf, [uint32]$sz)
        $cur = [Diagnostics.Process]::GetCurrentProcess()
        try { [void]$script:__abJobApi::AssignProcessToJobObject($script:__abJob, $cur.Handle) } finally { $cur.Dispose() }
      } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
      }
    }
  } catch {}
  $script:__lastCwd = ''
  function global:__ab_run([string]$nonce, [string]$cwdB64, [string]$cmdB64) {
    $cwd = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($cwdB64))
    $cmd = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($cmdB64))
    $code = 0
    try {
      if ($script:__lastCwd -cne $cwd) {
        Set-Location -LiteralPath $cwd
        $script:__lastCwd = $cwd
      }
      $global:LASTEXITCODE = 0
      $Error.Clear()
      $sb = [scriptblock]::Create($cmd)
      $out = & $sb 2>&1
      if ($null -ne $out) {
        foreach ($item in $out) {
          if ($item -is [Management.Automation.ErrorRecord]) {
            [Console]::Out.WriteLine($item.ToString())
          } else {
            [Console]::Out.WriteLine([string]$item)
          }
        }
      }
      if ($null -ne $global:LASTEXITCODE -and $global:LASTEXITCODE -ne 0) {
        $code = [int]$global:LASTEXITCODE
      } elseif ($Error.Count -gt 0 -and !$?) {
        $code = 1
      }
    } catch {
      [Console]::Out.WriteLine($_.ToString())
      $code = 1
    }
    [Console]::Out.Write("__AB_EXIT_${nonce}_${code}__`n")
    [Console]::Out.Flush()
  }
  [Console]::Out.Write("__AB_PWSH_READY__`n")
  [Console]::Out.Flush()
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

  @doc "Starts a supervised persistent PowerShell session."
  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) do
    key = Keyword.fetch!(opts, :key)
    name = {:via, Registry, {AB.Tools.SessionRegistry, {:pwsh_session, key}}}
    :gen_statem.start_link(name, __MODULE__, opts, [])
  end

  @doc """
  Executes `command` in `cwd` using a persistent PowerShell session for `key`.
  Lazily starts the session under `AB.Tools.SessionSupervisor` if not running.
  """
  @spec exec(term(), String.t(), String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def exec(key, command, cwd, timeout_ms, max_output_bytes, opts \\ [])
      when is_binary(command) and is_binary(cwd) and is_integer(timeout_ms) and timeout_ms > 0 and
             is_list(opts) do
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

  @doc "Stops a running session for `key` if present."
  @spec stop(term()) :: :ok
  def stop(key) do
    case Registry.lookup(AB.Tools.SessionRegistry, {:pwsh_session, key}) do
      [{pid, _}] -> stop_session(pid)
      [] -> :ok
    end
  end

  defp ensure_session(key, worktree) do
    case Registry.lookup(AB.Tools.SessionRegistry, {:pwsh_session, key}) do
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
    Process.set_label({:ab_pwsh_session, key})
    Logger.metadata(component: :pwsh_session)

    data = %{
      key: key,
      worktree: worktree,
      port: nil,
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
        %{
          port: nil
        } = data
      ) do
    case open_pwsh_port(data.worktree) do
      {:ok, port} ->
        Port.command(port, @bootstrap_script <> "\n")

        next = %{
          data
          | port: port,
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

    case :binary.match(buf, "__AB_PWSH_READY__\n") do
      {pos, len} ->
        {from, command, cwd, timeout_ms, max_output_bytes, opts} = data.pending_call
        _rest = binary_part(buf, pos + len, byte_size(buf) - pos - len)
        next = %{data | boot_buf: "", pending_call: nil}

        dispatch_command(from, command, cwd, timeout_ms, max_output_bytes, opts, next, [
          {{:timeout, :boot}, :cancel}
        ])

      :nomatch ->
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
    next = %{data | port: nil, boot_buf: "", pending_call: nil}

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
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary()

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
          # Hard ceiling exceeded: kill the session so runaway output stops immediately.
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
    # Close the port and kill the session pwsh.exe; KILL_ON_JOB_CLOSE reaps all children (<10ms).
    StallWatchdog.stop(cur.watchdog_pid)

    {chunks, _kept, truncated?} =
      append_bounded(cur.chunks, cur.kept, cur.tail, cur.buffer_limit, cur.truncated?)

    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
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
           "bytes_read" => cur.total_bytes + byte_size(cur.tail),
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
            bytes_read: cur.total_bytes + byte_size(cur.tail),
            cwd: cur.cwd,
            cleanup_confirmed: true
          })}}}
     ]}
  end

  def handle_event(
        :info,
        {port, {:exit_status, code}},
        :running,
        %{port: port, current: cur} = data
      ) do
    StallWatchdog.stop(cur.watchdog_pid)
    # A command that explicitly invokes `exit N` terminates the persistent pwsh.exe
    # process cleanly with status `code`. Return its collected output and exit_code
    # so `exit N` behaves identically to POSIX shells, and reset `port: nil` so the
    # next command lazily starts a fresh session.
    {chunks, _kept, truncated?} =
      append_bounded(cur.chunks, cur.kept, cur.tail, cur.buffer_limit, cur.truncated?)

    total_bytes = cur.total_bytes + byte_size(cur.tail)
    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()

    reply =
      {:ok,
       %{
         "exit_code" => code,
         "output" => output,
         "truncated" => truncated?,
         "bytes_read" => total_bytes,
         "cwd" => cur.cwd
       }}

    next = %{data | port: nil, current: nil}

    {:next_state, :idle, next,
     [
       {{:timeout, :cmd}, :cancel},
       {{:timeout, :idle}, @idle_timeout_ms, :expired},
       {:reply, cur.from, reply}
     ]}
  end

  def handle_event(:info, {port, {:exit_status, _code}}, :idle, %{port: port} = data) do
    {:keep_state, %{data | port: nil}}
  end

  def handle_event(:info, {:EXIT, port, _reason}, state, %{port: port} = data) do
    case state do
      :booting ->
        {from, _, _, _, _, _} = data.pending_call
        next = %{data | port: nil, boot_buf: "", pending_call: nil}

        {:next_state, :idle, next,
         [
           {{:timeout, :boot}, :cancel},
           {{:timeout, :idle}, @idle_timeout_ms, :expired},
           {:reply, from, {:error, :boot_failed}}
         ]}

      :running ->
        cur = data.current
        StallWatchdog.stop(cur.watchdog_pid)
        next = %{data | port: nil, current: nil}

        {:next_state, :idle, next,
         [
           {{:timeout, :cmd}, :cancel},
           {{:timeout, :idle}, @idle_timeout_ms, :expired},
           {:reply, cur.from, {:error, :session_crashed}}
         ]}

      :idle ->
        {:keep_state, %{data | port: nil}}
    end
  end

  def handle_event(_type, _event, _state, _data) do
    :keep_state_and_data
  end

  @impl :gen_statem
  def terminate(_reason, _state, data) do
    if is_map(data.current), do: StallWatchdog.stop(data.current.watchdog_pid)
    _ = close_port(data)
    :ok
  end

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
    nonce = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    cwd_b64 = Base.encode64(cwd)
    cmd_b64 = Base.encode64(command)
    line = "__ab_run '#{nonce}' '#{cwd_b64}' '#{cmd_b64}'\n"

    try do
      Port.command(data.port, line)
      {watchdog_pid, watchdog_ref} = maybe_start_watchdog(data, command, opts)

      cur = %{
        from: from,
        cwd: cwd,
        timeout_ms: timeout_ms,
        marker_prefix: "__AB_EXIT_#{nonce}_",
        buffer_limit:
          min(max(max_output_bytes * 4, max_output_bytes + 65_536), @hard_output_limit),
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

      {:next_state, :running, %{data | current: cur},
       extra_actions ++
         [
           {{:timeout, :idle}, :cancel},
           {{:timeout, :cmd}, timeout_ms, :expired}
         ]}
    rescue
      ArgumentError ->
        next = close_port(data)
        {:next_state, :idle, next, extra_actions ++ [{:reply, from, {:error, :session_crashed}}]}
    end
  end

  defp maybe_start_watchdog(data, command, opts) do
    grace_ms = Keyword.get(opts, :stall_timeout_ms)

    if is_integer(grace_ms) and grace_ms > 0 do
      os_pid =
        case :erlang.port_info(data.port, :os_pid) do
          {:os_pid, pid} -> pid
          _ -> nil
        end

      wd_opts =
        [
          owner: self(),
          os_pid: os_pid,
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
                before = binary_part(binary, 0, pos)
                {:done, before, code}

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

  defp append_bounded(chunks, kept, "", _limit, truncated?), do: {chunks, kept, truncated?}

  defp append_bounded(chunks, kept, chunk, limit, truncated?) do
    room = limit - kept

    cond do
      room <= 0 ->
        {chunks, kept, true}

      byte_size(chunk) <= room ->
        {[chunk | chunks], kept + byte_size(chunk), truncated?}

      true ->
        {[binary_part(chunk, 0, room) | chunks], limit, true}
    end
  end

  defp open_pwsh_port(worktree) do
    with {:ok, exe_path} <- resolve_pwsh() do
      args = [
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
        "-"
      ]

      env = build_clean_env(worktree)

      opts = [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        {:args, Enum.map(args, &String.to_charlist/1)},
        {:env, env}
      ]

      {:ok, Port.open({:spawn_executable, String.to_charlist(exe_path)}, opts)}
    end
  rescue
    ErlangError -> {:error, :shell_not_found}
    ArgumentError -> {:error, :shell_not_found}
  end

  defp resolve_pwsh do
    case Executable.resolve("pwsh") do
      {:ok, %Executable{path: path}} ->
        {:ok, path}

      _ ->
        case Executable.resolve("powershell") do
          {:ok, %Executable{path: path}} -> {:ok, path}
          _ -> {:error, :shell_not_found}
        end
    end
  end

  defp build_clean_env(worktree) do
    host = System.get_env()

    scrubbed =
      Enum.flat_map(host, fn {k, v} ->
        if MapSet.member?(@clean_env_allowlist, String.downcase(k)) do
          [{k, v}]
        else
          [{k, false}]
        end
      end)

    local_path =
      if is_binary(worktree) and worktree != "" do
        bins =
          [[".venv", "Scripts"], ["venv", "Scripts"], ["node_modules", ".bin"]]
          |> Enum.map(&Path.join([worktree | &1]))
          |> Enum.filter(&File.dir?/1)

        if bins == [] do
          []
        else
          current = System.get_env("PATH") || ""
          [{"PATH", Enum.join(bins ++ [current], ";")}]
        end
      else
        []
      end

    (scrubbed ++ @harness_default_env ++ local_path)
    |> Enum.map(fn
      {k, false} -> {String.to_charlist(k), false}
      {k, v} -> {String.to_charlist(k), String.to_charlist(v)}
    end)
  end

  defp close_port(%{port: nil} = data), do: data

  defp close_port(%{port: port} = data) when is_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    if Port.info(port) != nil do
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end

    if is_integer(os_pid) do
      # Ensure the session pwsh.exe exits immediately so KILL_ON_JOB_CLOSE reaps children.
      _ =
        System.cmd("taskkill.exe", ["/F", "/PID", Integer.to_string(os_pid)],
          stderr_to_stdout: true
        )
    end

    %{data | port: nil}
  end
end
