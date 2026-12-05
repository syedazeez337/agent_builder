defmodule AB.Process.Launcher do
  @moduledoc false
  use GenServer
  require Logger

  alias AB.Platform.Files
  alias AB.Process.{Guardian, Transport, WarmProtocol}

  @boot_timeout 18_000
  @heartbeat 500
  @control_timeout 4_000
  @max_jobs 32

  def start_link(_args), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def session(%{windows_backend: :warm, guardian: guardian} = session) do
    case GenServer.call(__MODULE__, {:session, guardian}, @boot_timeout + 500) do
      {:ok, nil} -> {:ok, session}
      {:ok, warm} -> {:ok, Map.put(session, :warm, warm)}
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :launcher_unavailable}
  end

  def session(session), do: {:ok, session}

  def launch(warm, worker, id, tokens, number, deadline) do
    request = {:launch, warm.generation, worker, id, tokens, number, deadline}
    GenServer.call(warm.controller, request, 2_000)
  catch
    :exit, _ -> {:error, :launcher_unavailable}
  end

  def cancel(%{controller: controller, generation: generation}, id),
    do: send(controller, {:cancel, generation, id, self()})

  @impl true
  def init(nil) do
    Process.flag(:message_queue_data, :off_heap)
    Process.flag(:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false})
    Process.set_label(:ab_process_launcher)
    Logger.metadata(rung: 2, component: :process_launcher)

    {:ok,
     %{
       phase: :booting,
       boot: nil,
       waiters: [],
       started: System.monotonic_time(),
       port: nil,
       port_monitor: nil,
       guardian: nil,
       guardian_monitor: nil,
       generation: nil,
       identity: nil,
       sequence: 1,
       ping: nil,
       jobs: %{},
       retry: 100
     }, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, state), do: {:noreply, start_boot(state)}

  @impl true
  def handle_call({:session, guardian}, from, %{phase: :booting, waiters: waiters} = state)
      when length(waiters) < @max_jobs,
      do: {:noreply, %{state | waiters: [{from, guardian} | waiters]}}

  def handle_call({:session, guardian}, _from, %{phase: :ready, guardian: guardian} = state),
    do: {:reply, {:ok, session_value(state)}, state}

  def handle_call({:session, _guardian}, _from, %{phase: :booting} = state),
    do: {:reply, {:error, :overloaded}, state}

  def handle_call({:session, _guardian}, _from, %{phase: :configuration_error} = state),
    do: {:reply, {:error, :job_object_unavailable}, state}

  def handle_call({:session, _guardian}, _from, state),
    do: {:reply, {:error, :launcher_unavailable}, state}

  def handle_call(
        {:launch, generation, worker, id, {token, proof}, number, deadline},
        _from,
        %{phase: :ready, generation: generation, port: port, jobs: jobs} = state
      )
      when is_port(port) and is_pid(worker) and number in 1..65_535 and is_integer(deadline) do
    remaining = min(deadline - System.monotonic_time(:millisecond), 12_000)

    cond do
      remaining <= 0 ->
        {:reply, {:error, :timeout}, state}

      not WarmProtocol.id?(id) or not WarmProtocol.id?(token) or not WarmProtocol.id?(proof) or
          Map.has_key?(jobs, id) ->
        {:reply, {:error, :registration_failed}, state}

      map_size(jobs) >= @max_jobs ->
        {:reply, {:error, :overloaded}, state}

      not Process.alive?(worker) ->
        {:reply, {:error, :owner_down}, state}

      true ->
        ref = Process.monitor(worker)

        operation = [
          "LAUNCH ",
          id,
          " ",
          Integer.to_string(number),
          " ",
          token,
          proof,
          " ",
          Integer.to_string(remaining)
        ]

        case command(state, operation) do
          {:ok, state} ->
            jobs = Map.put(jobs, id, %{worker: worker, ref: ref, phase: :dispatched})
            report(:dispatch, state, %{job_id: id}, %{queue_depth: map_size(jobs)})
            {:reply, :ok, %{state | jobs: jobs}}

          :error ->
            {:stop, :normal, {:error, :launcher_unavailable}, state}
        end
    end
  end

  def handle_call({:launch, _, _, _, _, _, _}, _from, state),
    do: {:reply, {:error, :launcher_unavailable}, state}

  @impl true
  def handle_info({ref, result}, %{boot: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_boot(%{state | boot: nil}, result)
  end

  def handle_info({:boot_timeout, ref}, %{boot: %Task{ref: ref, pid: pid}} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    Process.demonitor(ref, [:flush])
    retry(%{state | boot: nil}, :boot_timeout)
  end

  def handle_info(:retry, %{phase: :backoff} = state), do: {:noreply, start_boot(state)}

  def handle_info(:heartbeat, %{phase: :ready, ping: nil, port: port} = state)
      when is_port(port) do
    case command(state, "PING") do
      {:ok, state} ->
        Process.send_after(self(), {:control_timeout, state.sequence}, @control_timeout)
        {:noreply, %{state | ping: state.sequence}}

      :error ->
        {:stop, :normal, state}
    end
  end

  def handle_info({:control_timeout, seq}, %{ping: seq} = state) do
    report(:control_timeout, state)
    {:stop, :normal, state}
  end

  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) when is_port(port),
    do: native_reply(WarmProtocol.reply(line, state.generation), state)

  def handle_info({port, {:data, {:noeol, _}}}, %{port: port} = state) when is_port(port),
    do: {:stop, :normal, state}

  def handle_info({port, {:exit_status, _}}, %{port: port} = state) when is_port(port),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :port, _, _}, %{port_monitor: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{guardian_monitor: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{jobs: jobs} = state) do
    case Enum.find(jobs, fn {_id, job} -> job.ref == ref end) do
      {id, job} -> cancel_job(state, id, job)
      nil -> {:noreply, state}
    end
  end

  def handle_info({:cancel, generation, id, worker}, %{generation: generation} = state) do
    case Map.get(state.jobs, id) do
      %{worker: ^worker} = job -> cancel_job(state, id, job)
      _ -> {:noreply, state}
    end
  end

  def handle_info({:reap_warm_job, guardian, id}, %{guardian: guardian} = state) do
    case Map.fetch(state.jobs, id) do
      {:ok, job} -> cancel_job(state, id, job)
      :error -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status), do: Map.drop(status, [:state, :message, :reason, :log])

  defp start_boot(state) do
    parent = self()
    generation = Transport.id()
    task = Task.Supervisor.async(AB.Process.Launcher.Tasks, fn -> boot(parent, generation) end)
    Process.send_after(self(), {:boot_timeout, task.ref}, @boot_timeout)

    %{
      state
      | phase: :booting,
        boot: task,
        generation: generation,
        started: System.monotonic_time()
    }
  end

  defp boot(parent, generation) do
    Process.set_label({:ab_process_launcher_boot, generation})

    with {:ok, session} <- Guardian.session(),
         :ok <- Guardian.warm_command(session.guardian, :fence),
         {:ok, port} <-
           Transport.helper(session.helper, "warm", generation, helper_env(session.dir)) do
      case prepare(port, parent, generation, session) do
        {:ok, ^port, _, _} = ready ->
          ready

        result ->
          if Port.info(port), do: Port.close(port)
          result
      end
    end
  catch
    :exit, _ -> {:error, :launcher_unavailable}
  end

  defp helper_env(dir) do
    test_dir = Application.get_env(:ab_process, :windows_test_dir)
    [{"AB_PROCESS_SESSION", dir}, {"AB_PROCESS_WARM_TEST_DIR", test_dir || false}]
  end

  defp prepare(port, parent, generation, session) do
    deadline = System.monotonic_time(:millisecond) + @boot_timeout

    with {:os_pid, pid} <- Port.info(port, :os_pid),
         {:ok, "IDENTITY " <> pid_line} <- recv(port, deadline),
         true <- pid_line == Integer.to_string(pid),
         {:ok, ticks} <- recv(port, deadline),
         true <- Regex.match?(~r/\A[0-9]{1,20}\z/, ticks),
         {:ok, command} <- recv(port, deadline),
         true <-
           String.contains?(command, generation) and not String.contains?(command, ["\r", "\n"]),
         identity = [pid_line, "\n", ticks, "\n", command, "\n"],
         {:ok, _} <-
           Files.write_new(Path.join(session.dir, "warm"), [
             "warm-v1\n",
             generation,
             "\n",
             identity
           ]),
         :ok <- Guardian.warm_command(session.guardian, :watch),
         true <- Port.command(port, WarmProtocol.command(generation, 1, "PROBE"), [:nosuspend]),
         {:ok, reply} <- recv(port, deadline) do
      case WarmProtocol.reply(reply, generation) do
        :ready ->
          true = Port.connect(port, parent)
          Process.unlink(port)
          {:ok, port, session.guardian, identity}

        :fallback ->
          {:ok, session.guardian}

        :unavailable ->
          {:error, :job_object_unavailable}

        _ ->
          {:error, :probe_failed}
      end
    else
      _ -> {:error, :probe_failed}
    end
  end

  defp recv(port, deadline) do
    receive do
      {^port, {:data, {:eol, line}}} -> {:ok, line}
      {^port, _} -> {:error, :helper_failed}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :probe_timeout}
    end
  end

  defp finish_boot(state, {:ok, port, guardian, identity}) do
    state = %{
      state
      | port: port,
        port_monitor: Port.monitor(port),
        identity: identity
    }

    Process.send_after(self(), :heartbeat, @heartbeat)
    ready(state, guardian, :ready)
  end

  defp finish_boot(state, {:ok, guardian}), do: ready(state, guardian, :fallback)

  defp finish_boot(state, {:error, :job_object_unavailable} = error) do
    reply_waiters(state, error)
    report(:job_object_unavailable, state)
    {:noreply, %{state | phase: :configuration_error, waiters: []}}
  end

  defp finish_boot(state, {:error, reason}), do: retry(state, reason)

  defp ready(state, guardian, outcome) do
    state = %{
      state
      | phase: :ready,
        guardian: guardian,
        guardian_monitor: Process.monitor(guardian)
    }

    reply_waiters(state, {:ok, session_value(state)})
    report(outcome, state, %{}, %{duration: System.monotonic_time() - state.started})
    {:noreply, %{state | waiters: []}}
  end

  defp retry(state, reason) do
    reply_waiters(state, {:error, :launcher_unavailable})
    report(reason, state, %{}, %{duration: System.monotonic_time() - state.started})
    Process.send_after(self(), :retry, state.retry)
    {:noreply, %{state | phase: :backoff, waiters: [], retry: min(state.retry * 2, 4_000)}}
  end

  defp reply_waiters(state, result) do
    Enum.each(state.waiters, fn {{_, _} = from, guardian} ->
      reply =
        if is_nil(state.guardian) or guardian == state.guardian,
          do: result,
          else: {:error, :guardian_unavailable}

      GenServer.reply(from, reply)
    end)
  end

  defp session_value(%{port: nil}), do: nil

  defp session_value(state),
    do: %{controller: self(), generation: state.generation, identity: state.identity}

  defp command(state, operation) do
    sequence = state.sequence + 1
    frame = WarmProtocol.command(state.generation, sequence, operation)

    if Port.command(state.port, frame, [:nosuspend]),
      do: {:ok, %{state | sequence: sequence}},
      else: :error
  rescue
    ArgumentError -> :error
  end

  defp cancel_job(state, _id, %{phase: :cancelling}), do: {:noreply, state}

  defp cancel_job(state, id, job) do
    case command(state, ["CANCEL ", id]) do
      {:ok, state} ->
        {:noreply, %{state | jobs: Map.put(state.jobs, id, %{job | phase: :cancelling})}}

      :error ->
        {:stop, :normal, state}
    end
  end

  defp native_reply({:pong, seq}, %{ping: seq} = state) do
    Process.send_after(self(), :heartbeat, @heartbeat)
    {:noreply, %{state | ping: nil}}
  end

  defp native_reply({:created, id, ticks}, state),
    do: forward(state, id, ["CREATED ", Integer.to_string(ticks)], false)

  defp native_reply({:cleanup, id, millis}, state),
    do: forward(state, id, ["CLEANUP ", Integer.to_string(millis)], false)

  defp native_reply({:input, id}, state), do: forward(state, id, "INPUT", false)

  defp native_reply({:exit, id, status}, state),
    do: forward(state, id, ["EXIT ", Integer.to_string(status)], true)

  defp native_reply({:clean, id}, state), do: forward(state, id, "CLEAN", true)
  defp native_reply({:spawn, id}, state), do: forward(state, id, "SPAWN", true)
  defp native_reply({:job_failed, id}, state), do: forward(state, id, "JOB_FAILED", true)
  defp native_reply({:timed_out, id}, state), do: forward(state, id, "TIMED_OUT", true)
  defp native_reply({:failed, id}, state), do: forward(state, id, nil, true)
  defp native_reply(_, state), do: {:stop, :normal, state}

  defp forward(state, id, line, terminal?) do
    case Map.fetch(state.jobs, id) do
      {:ok, job} ->
        if line, do: send(job.worker, {self(), {:data, {:eol, IO.iodata_to_binary(line)}}})

        if terminal? do
          send(job.worker, {self(), {:exit_status, 0}})
          Process.demonitor(job.ref, [:flush])
          {:noreply, %{state | jobs: Map.delete(state.jobs, id)}}
        else
          {:noreply, state}
        end

      :error ->
        {:stop, :normal, state}
    end
  end

  defp report(outcome, state, metadata \\ %{}, measurements \\ %{count: 1}) do
    metadata = Map.merge(metadata, %{generation: state.generation, outcome: outcome})
    :telemetry.execute([:ab, :process, :launcher], measurements, metadata)
    Logger.debug("Windows launcher state changed", metadata)
  end
end
