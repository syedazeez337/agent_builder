defmodule AB.Process.WinDaemon do
  @moduledoc """
  Persistent single-daemon Windows process host for `AB.Process` (ADR 0003 / #53 / #70 / #153).

  Keeps ONE warm `pwsh.exe` (falling back to `powershell.exe` 5.1) daemon alive per BEAM
  node over a single authenticated, binary-framed loopback TCP connection. Every launched
  target gets its own `KILL_ON_JOB_CLOSE` Win32 Job Object while the daemon stays outside
  every child job, eliminating per-command PowerShell startup (~300 ms), .NET CLR shutdown
  (~150 ms), per-job TCP handshakes, and per-job fsyncs.
  """

  use GenServer

  alias AB.Platform.Executable
  alias AB.Platform.Executable.Launch
  alias AB.Process.Transport

  @boot_timeout_ms 15_000
  @restart_delay_ms 1_000
  @max_heap_words 16_000_000

  @type_launch 1
  @type_stdin 2
  @type_stdin_eof 3
  @type_cancel 4

  @type_input_ready 10
  @type_data 11
  @type_exit 12
  @type_spawn_failed 13
  @type_stdin_ack 14
  @type_cancelled 15
  @type_stdin_closed 16

  @doc "Starts the supervised `AB.Process.WinDaemon` server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Returns `true` if the Windows persistent daemon is booted and ready."
  @spec ready?(GenServer.server()) :: boolean()
  def ready?(server \\ __MODULE__) do
    if AB.Platform.os_family() == :windows and enabled?() do
      GenServer.call(server, :ready?, 1_000)
    else
      false
    end
  catch
    :exit, _ -> false
  end

  @doc "Launches `launch` under the persistent Windows daemon for `worker_pid`."
  @spec launch(
          String.t(),
          pid(),
          Launch.t(),
          map(),
          GenServer.server()
        ) :: :ok | {:error, term()}
  def launch(job_id, worker_pid, %Launch{} = launch, opts, server \\ __MODULE__)
      when is_binary(job_id) and byte_size(job_id) == 32 and is_pid(worker_pid) do
    GenServer.call(server, {:launch, job_id, worker_pid, launch, opts}, 5_000)
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  @doc "Writes raw stdin bytes to a daemon-managed job."
  @spec write_stdin(String.t(), binary(), GenServer.server()) :: :ok | {:error, term()}
  def write_stdin(job_id, data, server \\ __MODULE__)
      when is_binary(job_id) and byte_size(job_id) == 32 and is_binary(data) do
    GenServer.call(server, {:stdin, job_id, data}, 2_000)
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  @doc "Closes stdin on a daemon-managed job."
  @spec close_stdin(String.t(), GenServer.server()) :: :ok
  def close_stdin(job_id, server \\ __MODULE__)
      when is_binary(job_id) and byte_size(job_id) == 32 do
    GenServer.cast(server, {:stdin_eof, job_id})
  end

  @doc "Cancels a daemon-managed job via `TerminateJobObject`."
  @spec cancel(String.t(), GenServer.server()) :: :ok
  def cancel(job_id, server \\ __MODULE__)
      when is_binary(job_id) and byte_size(job_id) == 32 do
    GenServer.cast(server, {:cancel, job_id})
  end

  defp enabled? do
    Application.get_env(:ab_process, :win_daemon_enabled, true)
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    Process.set_label(:ab_process_win_daemon)

    active? = AB.Platform.os_family() == :windows and Keyword.get(opts, :enabled, enabled?())

    state = %{
      active?: active?,
      phase: if(active?, do: :booting, else: :disabled),
      listener: nil,
      socket: nil,
      port: nil,
      token: nil,
      boot_timer: nil,
      recv_buf: <<>>,
      jobs: %{},
      monitors: %{}
    }

    if active? do
      {:ok, state, {:continue, :boot}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:boot, state) do
    {:noreply, start_daemon(state)}
  end

  @impl GenServer
  def handle_call(:ready?, _from, state) do
    {:reply, state.phase == :ready and not is_nil(state.socket), state}
  end

  def handle_call(
        {:launch, job_id, worker_pid, %Launch{} = launch, opts},
        _from,
        %{
          phase: :ready,
          socket: socket
        } = state
      ) do
    env_mode = Map.get(opts, :env_mode, :inherit)

    {wire_env_mode, wire_env} =
      case env_mode do
        :inherit ->
          merged =
            System.get_env()
            |> Map.merge(Map.new(launch.env))
            |> Enum.map(fn {k, v} -> [k, v] end)

          {"clean", merged}

        other ->
          {Atom.to_string(other), Enum.map(launch.env, fn {k, v} -> [k, v] end)}
      end

    payload =
      JSON.encode!(%{
        "exe" => launch.executable,
        "args" => launch.args,
        "env" => wire_env,
        "cwd" => Map.get(opts, :cwd) || "",
        "env_mode" => wire_env_mode,
        "stdin_close" => Map.get(opts, :stdin_close, false)
      })

    case send_frame(socket, job_id, @type_launch, payload) do
      :ok ->
        ref = Process.monitor(worker_pid)
        jobs = Map.put(state.jobs, job_id, {worker_pid, ref})
        monitors = Map.put(state.monitors, ref, job_id)
        {:reply, :ok, %{state | jobs: jobs, monitors: monitors}}

      {:error, reason} ->
        {:reply, {:error, reason}, crash_daemon(state)}
    end
  end

  def handle_call({:launch, _, _, _, _}, _from, state) do
    {:reply, {:error, :daemon_unavailable}, state}
  end

  def handle_call({:stdin, job_id, data}, _from, %{phase: :ready, socket: socket} = state) do
    if Map.has_key?(state.jobs, job_id) do
      case send_frame(socket, job_id, @type_stdin, data) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, reason}, crash_daemon(state)}
      end
    else
      {:reply, {:error, :stdin_closed}, state}
    end
  end

  def handle_call({:stdin, _, _}, _from, state) do
    {:reply, {:error, :daemon_unavailable}, state}
  end

  @impl GenServer
  def handle_cast({:stdin_eof, job_id}, %{phase: :ready, socket: socket} = state) do
    if Map.has_key?(state.jobs, job_id) do
      _ = send_frame(socket, job_id, @type_stdin_eof, <<>>)
    end

    {:noreply, state}
  end

  def handle_cast({:cancel, job_id}, %{phase: :ready, socket: socket} = state) do
    if Map.has_key?(state.jobs, job_id) do
      _ = send_frame(socket, job_id, @type_cancel, <<>>)
    end

    {:noreply, state}
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:accepted, socket}, %{phase: :booting, listener: listener} = state) do
    if listener, do: :gen_tcp.close(listener)
    if state.boot_timer, do: Process.cancel_timer(state.boot_timer)
    :inet.setopts(socket, active: true, packet: :raw)

    {:noreply,
     %{state | phase: :ready, listener: nil, socket: socket, boot_timer: nil, recv_buf: <<>>}}
  end

  def handle_info({:accept_failed, _reason}, %{phase: :booting} = state) do
    {:noreply, crash_daemon(state)}
  end

  def handle_info({:tcp, socket, chunk}, %{socket: socket} = state) do
    {next_buf, next_state} = drain_frames(state.recv_buf <> chunk, state)
    {:noreply, %{next_state | recv_buf: next_buf}}
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    {:noreply, crash_daemon(state)}
  end

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state) do
    {:noreply, crash_daemon(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {job_id, monitors} ->
        jobs = Map.delete(state.jobs, job_id)

        if state.phase == :ready and not is_nil(state.socket) do
          _ = send_frame(state.socket, job_id, @type_cancel, <<>>)
        end

        {:noreply, %{state | jobs: jobs, monitors: monitors}}
    end
  end

  def handle_info({port, {:exit_status, _code}}, %{port: port} = state) do
    {:noreply, crash_daemon(%{state | port: nil})}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state) do
    {:noreply, crash_daemon(%{state | port: nil})}
  end

  def handle_info(:boot_timeout, %{phase: :booting} = state) do
    {:noreply, crash_daemon(state)}
  end

  def handle_info(:restart, %{active?: true, phase: :restarting} = state) do
    {:noreply, start_daemon(state)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    cleanup_resources(state)
    :ok
  end

  defp start_daemon(state) do
    cleanup_resources(state)

    with {:ok, {exe, base_args}} <- daemon_executable(),
         {:ok, listener} <-
           :gen_tcp.listen(0,
             ip: {127, 0, 0, 1},
             mode: :binary,
             packet: :line,
             active: false,
             nodelay: true,
             recbuf: 65_536,
             sndbuf: 65_536
           ),
         {:ok, {_ip, tcp_port}} <- :inet.sockname(listener) do
      token = Transport.id()
      args = base_args ++ [Integer.to_string(tcp_port), token]

      port_opts = [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        {:line, 4096},
        {:args, Enum.map(args, &String.to_charlist/1)}
      ]

      port = Port.open({:spawn_executable, String.to_charlist(exe)}, port_opts)
      owner = self()

      Task.Supervisor.start_child(AB.Process.Tasks, fn ->
        case accept_and_auth(listener, token, owner) do
          {:ok, sock} -> send(owner, {:accepted, sock})
          {:error, reason} -> send(owner, {:accept_failed, reason})
        end
      end)

      timer = Process.send_after(self(), :boot_timeout, @boot_timeout_ms)

      %{
        state
        | phase: :booting,
          listener: listener,
          socket: nil,
          port: port,
          token: token,
          boot_timer: timer,
          recv_buf: <<>>
      }
    else
      _ ->
        Process.send_after(self(), :restart, @restart_delay_ms)
        %{state | phase: :restarting}
    end
  rescue
    _ ->
      Process.send_after(self(), :restart, @restart_delay_ms)
      %{state | phase: :restarting}
  end

  defp accept_and_auth(listener, token, owner) do
    expected = token <> "\n"

    with {:ok, sock} <- :gen_tcp.accept(listener, @boot_timeout_ms),
         {:ok, ^expected} <- :gen_tcp.recv(sock, 0, 5_000),
         :ok <- :gen_tcp.controlling_process(sock, owner) do
      {:ok, sock}
    else
      {:ok, _bad} -> {:error, :bad_token}
      {:error, reason} -> {:error, reason}
    end
  end

  defp daemon_executable do
    script =
      :ab_process
      |> :code.priv_dir()
      |> List.to_string()
      |> Path.join("win_daemon.ps1")

    args = [
      "-NoLogo",
      "-NoProfile",
      "-NonInteractive",
      "-ExecutionPolicy",
      "Bypass",
      "-File",
      script
    ]

    case Executable.resolve("pwsh") do
      {:ok, %Executable{path: path}} ->
        {:ok, {path, args}}

      _ ->
        system = System.get_env("SystemRoot", "C:\\Windows")
        exe = Path.join(system, "System32/WindowsPowerShell/v1.0/powershell.exe")

        case Executable.resolve(exe) do
          {:ok, %Executable{path: path}} -> {:ok, {path, args}}
          err -> err
        end
    end
  end

  defp drain_frames(
         <<job_id::binary-size(32), type::8, len::32-big, payload::binary-size(len),
           rest::binary>>,
         state
       ) do
    next_state = dispatch_daemon_frame(job_id, type, payload, state)
    drain_frames(rest, next_state)
  end

  defp drain_frames(incomplete, state), do: {incomplete, state}

  defp dispatch_daemon_frame(job_id, type, payload, state) do
    case Map.get(state.jobs, job_id) do
      nil ->
        state

      {worker_pid, ref} ->
        case type do
          @type_input_ready ->
            send(worker_pid, {:win_daemon, job_id, :input_ready})
            state

          @type_data ->
            send(worker_pid, {:win_daemon, job_id, {:data, payload}})
            state

          @type_stdin_ack ->
            send(worker_pid, {:win_daemon, job_id, :stdin_ack})
            state

          @type_stdin_closed ->
            send(worker_pid, {:win_daemon, job_id, :stdin_closed})
            state

          @type_exit ->
            <<code::32-big>> = payload
            send(worker_pid, {:win_daemon, job_id, {:exit, code}})
            drop_job(state, job_id, ref)

          @type_spawn_failed ->
            send(worker_pid, {:win_daemon, job_id, :spawn_failed})
            drop_job(state, job_id, ref)

          @type_cancelled ->
            send(worker_pid, {:win_daemon, job_id, :cancelled})
            drop_job(state, job_id, ref)

          _ ->
            state
        end
    end
  end

  defp drop_job(state, job_id, ref) do
    Process.demonitor(ref, [:flush])
    %{state | jobs: Map.delete(state.jobs, job_id), monitors: Map.delete(state.monitors, ref)}
  end

  defp send_frame(socket, job_id, type, payload) do
    len = byte_size(payload)
    :gen_tcp.send(socket, [job_id, <<type::8, len::32-big>>, payload])
  end

  defp crash_daemon(state) do
    Enum.each(state.jobs, fn {job_id, {worker_pid, ref}} ->
      Process.demonitor(ref, [:flush])
      send(worker_pid, {:win_daemon, job_id, :daemon_crashed})
    end)

    cleanup_resources(state)

    if state.active? do
      Process.send_after(self(), :restart, @restart_delay_ms)
    end

    %{
      state
      | phase: if(state.active?, do: :restarting, else: :disabled),
        listener: nil,
        socket: nil,
        port: nil,
        boot_timer: nil,
        recv_buf: <<>>,
        jobs: %{},
        monitors: %{}
    }
  end

  defp cleanup_resources(state) do
    if state.boot_timer, do: Process.cancel_timer(state.boot_timer)
    if state.socket, do: :gen_tcp.close(state.socket)
    if state.listener, do: :gen_tcp.close(state.listener)

    if is_port(state.port) and Port.info(state.port) != nil do
      try do
        Port.close(state.port)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end
end
