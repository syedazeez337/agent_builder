defmodule AB.Process.Guardian do
  @moduledoc false
  use GenServer
  require Logger

  alias AB.Process.Transport

  @boot_timeout 18_000
  @reap_timeout 10_000
  @retry_min 100
  @retry_max 4_000
  @sweep_min 1_000
  @sweep_max 10_000
  @orphan_sweep_interval 5_000
  @max_in_flight_reaps 32
  @max_pending_reaps 128
  @max_reap_waiters_per_id 8
  @max_reap_waiters 32
  @reaps_per_sweep 4
  @scan_max_heap_size 2_000_000
  @hex_digits ~w(0 1 2 3 4 5 6 7 8 9 a b c d e f)
  @hex_shards for a <- @hex_digits, b <- @hex_digits, do: a <> b

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  def session(server \\ __MODULE__), do: GenServer.call(server, :session, @boot_timeout + 1_000)

  def warm_command(server, command) when command in [:fence, :watch] do
    GenServer.call(server, {:warm_command, command}, @reap_timeout + 500)
  catch
    :exit, _ -> {:error, :guardian_unavailable}
  end

  def reap_lease(id, timeout \\ 4_500, server \\ __MODULE__)
      when is_binary(id) and is_integer(timeout) and timeout > 0 do
    GenServer.call(server, {:reap_lease, id, timeout}, timeout)
  catch
    :exit, _reason -> {:error, :guardian_unavailable}
  end

  def schedule_reap(id, timeout \\ 500, server \\ __MODULE__)
      when is_binary(id) and is_integer(timeout) and timeout > 0 do
    GenServer.call(server, {:schedule_reap, id}, timeout)
  catch
    :exit, _reason -> {:error, :guardian_unavailable}
  end

  def track_worker(id, pid \\ self(), server \\ __MODULE__)
      when is_binary(id) and is_pid(pid) do
    GenServer.call(server, {:track_worker, id, pid}, 2_000)
  catch
    :exit, _reason -> {:error, :guardian_unavailable}
  end

  def untrack_worker(id, pid \\ self(), server \\ __MODULE__)
      when is_binary(id) and is_pid(pid) do
    GenServer.cast(server, {:untrack_worker, id, pid})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.set_label(:ab_process_guardian)
    Logger.metadata(rung: 2, component: :process_guardian)
    sweep_min = Keyword.get(opts, :sweep_min, @sweep_min)
    sweep_max = Keyword.get(opts, :sweep_max, @sweep_max)
    orphan_sweep_interval = Keyword.get(opts, :orphan_sweep_interval, @orphan_sweep_interval)
    reap_timeout = Keyword.get(opts, :reap_timeout, @reap_timeout)
    max_pending_reaps = Keyword.get(opts, :max_pending_reaps, @max_pending_reaps)
    scan_max_heap_size = Keyword.get(opts, :scan_max_heap_size, @scan_max_heap_size)

    state = %{
      phase: :booting,
      config_error: nil,
      port: nil,
      monitor: nil,
      timer: nil,
      command_timer: nil,
      sweep_timer: nil,
      orphan_sweep_timer: nil,
      session_scan_task: nil,
      session_sweep_cursor: nil,
      current_session_dirty: false,
      sweep_in_flight: false,
      dead_sessions_pending: false,
      pending_reaps: [],
      in_flight_reaps: %{},
      reap_seq: 0,
      reap_timeout: reap_timeout,
      max_pending_reaps: max_pending_reaps,
      scan_max_heap_size: scan_max_heap_size,
      sweep_min: sweep_min,
      sweep_max: sweep_max,
      sweep_interval: sweep_min,
      orphan_sweep_interval: orphan_sweep_interval,
      workers: %{},
      worker_monitors: %{},
      reap_waiters: %{},
      waiters: [],
      warm_request: nil,
      windows_backend: Keyword.get(opts, :windows_backend, :per_job),
      dir: nil,
      retry: @retry_min,
      root: Keyword.fetch!(opts, :root),
      helper: Keyword.fetch!(opts, :helper),
      open: Keyword.get(opts, :open, &Transport.helper/4)
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, %{root: {:error, reason}} = state),
    do: invalid_configuration(state, reason)

  def handle_continue(:start, %{helper: {:error, reason}} = state),
    do: invalid_configuration(state, reason)

  def handle_continue(:start, state) do
    start_attempt(state)
  end

  defp invalid_configuration(state, reason) do
    report(reason)
    {:noreply, %{state | phase: :configuration_error}}
  end

  defp start_attempt(state) do
    id = Transport.id()

    with {:ok, root} <- state.root,
         {:ok, helper} <- state.helper,
         {:ok, port} <- state.open.(helper, "guardian", id, guardian_env(state, root)) do
      monitor = Port.monitor(port)
      timer = Process.send_after(self(), {:boot_timeout, monitor}, @boot_timeout)

      {:noreply,
       %{
         state
         | phase: :booting,
           port: port,
           monitor: monitor,
           dir: Path.join(root, "s-" <> id),
           timer: timer
       }}
    else
      {:error, reason} -> {:noreply, retry(state, reason)}
    end
  end

  defp guardian_env(state, root) do
    base = [{"AB_PROCESS_ROOT", root}]
    previous = :persistent_term.get({__MODULE__, :warm_session}, nil)

    base =
      case previous do
        {^root, dir} -> [{"AB_PROCESS_PREVIOUS_SESSION", Path.basename(dir)} | base]
        _ -> base
      end

    if state.windows_backend == :warm do
      [
        {"AB_PROCESS_WARM_GUARDIAN", "1"},
        {"AB_PROCESS_NODE_PID", System.pid()},
        {"AB_PROCESS_WARM_TEST_DIR", Application.get_env(:ab_process, :windows_test_dir) || false}
        | base
      ]
    else
      base
    end
  end

  @impl true
  def handle_call(:session, _from, %{phase: :ready} = state),
    do: {:reply, {:ok, session_value(state)}, state}

  def handle_call(:session, from, %{phase: :booting, waiters: waiters} = state)
      when length(waiters) < 32,
      do: {:noreply, %{state | waiters: [from | waiters]}}

  def handle_call(:session, _from, %{phase: :booting} = state),
    do: {:reply, {:error, :overloaded}, state}

  def handle_call(:session, _from, %{phase: :configuration_error, config_error: err} = state)
      when not is_nil(err),
      do: {:reply, {:error, err}, state}

  def handle_call(:session, _from, state), do: {:reply, {:error, :guardian_unavailable}, state}

  def handle_call(
        {:warm_command, command},
        from,
        %{phase: :ready, windows_backend: :warm, warm_request: nil} = state
      ) do
    frame = if command == :fence, do: "FENCE\n", else: "WATCH\n"

    if send_port_command(state.port, frame) do
      token = make_ref()
      timer = Process.send_after(self(), {:warm_timeout, token}, @reap_timeout)
      {:noreply, %{state | warm_request: {from, timer, token}}}
    else
      {:reply, {:error, :guardian_unavailable}, state}
    end
  end

  def handle_call({:warm_command, _command}, _from, state),
    do: {:reply, {:error, :guardian_unavailable}, state}

  def handle_call({:reap_lease, id, timeout}, from, %{phase: :ready, port: port} = state)
      when is_port(port) and is_integer(timeout) and timeout > 0 do
    state = prune_reap_waiters(state)

    cond do
      not valid_id?(id) ->
        {:reply, {:error, :invalid_id}, state}

      Map.has_key?(state.in_flight_reaps, id) ->
        case add_reap_waiter(state, id, from, timeout) do
          {:ok, state} -> {:noreply, state}
          {:error, :overloaded} -> {:reply, {:error, :overloaded}, state}
        end

      map_size(state.in_flight_reaps) < @max_in_flight_reaps ->
        case add_reap_waiter(state, id, from, timeout) do
          {:ok, next_state} ->
            if send_port_command(port, "REAP #{id}\n") do
              notify_warm_reap(state, id)
              seq = next_state.reap_seq + 1
              in_flight = Map.put(next_state.in_flight_reaps, id, %{kind: :initial, seq: seq})
              pending = List.delete(next_state.pending_reaps, id)

              next_state =
                %{
                  next_state
                  | in_flight_reaps: in_flight,
                    pending_reaps: pending,
                    reap_seq: seq
                }
                |> ensure_command_timer()

              {:noreply, next_state}
            else
              {reply, state} = queue_or_overflow(state, id, true, :overloaded)
              {:reply, reply, state}
            end

          {:error, :overloaded} ->
            {reply, state} = queue_or_overflow(state, id, true, :overloaded)
            {:reply, reply, state}
        end

      true ->
        {reply, state} = queue_or_overflow(state, id, true, :overloaded)
        {:reply, reply, state}
    end
  end

  def handle_call({:reap_lease, _id, _timeout}, _from, state),
    do: {:reply, {:error, :guardian_unavailable}, state}

  def handle_call({:schedule_reap, id}, _from, %{phase: :ready} = state) do
    cond do
      not valid_id?(id) ->
        {:reply, {:error, :invalid_id}, state}

      Map.has_key?(state.in_flight_reaps, id) or id in state.pending_reaps ->
        {:reply, :ok, state}

      true ->
        case enqueue_pending_reap(state, id, true) do
          {:ok, state} -> {:reply, :ok, state}
          {:error, :reap_queue_full, state} -> {:reply, {:error, :reap_queue_full}, state}
        end
    end
  end

  def handle_call({:schedule_reap, _id}, _from, state),
    do: {:reply, {:error, :guardian_unavailable}, state}

  def handle_call({:track_worker, id, pid}, _from, %{phase: :ready} = state) do
    cond do
      not valid_id?(id) ->
        {:reply, {:error, :invalid_id}, state}

      not Process.alive?(pid) ->
        {:reply, {:error, :owner_down}, state}

      true ->
        state = remove_tracked_worker(state, id)
        ref = Process.monitor(pid)
        workers = Map.put(state.workers, id, {pid, ref})
        monitors = Map.put(state.worker_monitors, ref, id)
        {:reply, :ok, %{state | workers: workers, worker_monitors: monitors}}
    end
  end

  def handle_call({:track_worker, _id, _pid}, _from, state),
    do: {:reply, {:error, :guardian_unavailable}, state}

  @impl true
  def handle_cast({:untrack_worker, id, pid}, state) do
    case Map.get(state.workers, id) do
      {^pid, ref} ->
        Process.demonitor(ref, [:flush])
        workers = Map.delete(state.workers, id)
        monitors = Map.delete(state.worker_monitors, ref)
        {:noreply, %{state | workers: workers, worker_monitors: monitors}}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {port, {:data, {:eol, "WARM " <> result}}},
        %{port: port, warm_request: {from, timer, _}} = state
      )
      when result in ["ok", "pending"] do
    Process.cancel_timer(timer)
    GenServer.reply(from, if(result == "ok", do: :ok, else: {:error, :recovery_pending}))
    {:noreply, %{state | warm_request: nil}}
  end

  def handle_info({:warm_timeout, token}, %{warm_request: {from, _, token}} = state) do
    GenServer.reply(from, {:error, :guardian_unavailable})
    report(:warm_command_timeout)
    {:stop, :normal, %{state | warm_request: nil}}
  end

  def handle_info({port, {:data, {:eol, "READY"}}}, %{port: port, phase: :booting} = state) do
    Process.cancel_timer(state.timer)

    if state.windows_backend == :warm do
      {:ok, root} = state.root
      :persistent_term.put({__MODULE__, :warm_session}, {root, state.dir})
    end

    Enum.each(state.waiters, &GenServer.reply(&1, {:ok, session_value(state)}))
    report(:ready)

    state =
      %{state | phase: :ready, timer: nil, waiters: []}
      |> ensure_orphan_sweep_timer()
      |> maybe_schedule_sweep()

    {:noreply, state}
  end

  def handle_info(
        {port, {:data, {:eol, "UNAVAILABLE job_object"}}},
        %{port: port, phase: :booting} = state
      ) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.monitor, do: Port.demonitor(state.monitor, [:flush])
    close(port)
    Enum.each(state.waiters, &GenServer.reply(&1, {:error, :job_object_unavailable}))
    report(:job_object_unavailable)

    Logger.error(
      "Windows Job Object assignment failed; nested jobs may be restricted by an enclosing job",
      outcome: :job_object_unavailable
    )

    {:noreply,
     %{
       state
       | phase: :configuration_error,
         config_error: :job_object_unavailable,
         port: nil,
         monitor: nil,
         timer: nil,
         waiters: []
     }}
  end

  def handle_info({port, {:data, {:eol, "PENDING"}}}, %{port: port} = state) do
    report(:recovery_pending)
    state = %{state | dead_sessions_pending: true, sweep_in_flight: false}

    state =
      if state.phase == :ready do
        state |> refresh_command_timer() |> maybe_schedule_sweep()
      else
        state
      end

    {:noreply, state}
  end

  def handle_info({port, {:data, {:eol, "SWEPT"}}}, %{port: port} = state) do
    state =
      %{state | dead_sessions_pending: false, sweep_in_flight: false}
      |> refresh_command_timer()
      |> settle_sweep_timer()

    {:noreply, state}
  end

  def handle_info({port, {:data, {:eol, "REAPED " <> rest}}}, %{port: port} = state) do
    case String.split(rest, " ", parts: 2) do
      [id, status] ->
        {entry, in_flight} = Map.pop(state.in_flight_reaps, id)
        kind = if entry, do: entry.kind, else: :initial
        {waiters, remaining} = Map.pop(state.reap_waiters, id, [])
        state = %{state | in_flight_reaps: in_flight, reap_waiters: remaining}
        state = if entry, do: fail_skipped_reaps(state, entry.seq), else: state

        {reply, state} =
          if status == "ok" do
            if kind in [:retry, :sweep], do: report(:reap_recovered)
            state = %{state | pending_reaps: List.delete(state.pending_reaps, id)}
            {:ok, settle_sweep_timer(state)}
          else
            report(:recovery_pending)
            requeue_failed_reap(state, id, kind)
          end

        reply_live_waiters(waiters, reply)
        {:noreply, refresh_command_timer(state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep, %{phase: :ready, port: port} = state) when is_port(port) do
    state = %{state | sweep_timer: nil}

    if sweep_needed?(state) do
      state = %{state | sweep_interval: min(state.sweep_interval * 2, state.sweep_max)}
      {:noreply, dispatch_sweep(port, state)}
    else
      {:noreply, %{state | sweep_interval: state.sweep_min}}
    end
  end

  def handle_info(:sweep, state), do: {:noreply, %{state | sweep_timer: nil}}

  def handle_info(:orphan_sweep, %{phase: :ready, port: port} = state) when is_port(port) do
    state =
      %{state | orphan_sweep_timer: nil}
      |> start_session_scan()
      |> ensure_orphan_sweep_timer()

    {:noreply, state}
  end

  def handle_info(:orphan_sweep, state), do: {:noreply, %{state | orphan_sweep_timer: nil}}

  def handle_info({ref, result}, %{session_scan_task: {ref, _}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | session_scan_task: nil}

    case {state.phase, state.port, result} do
      {:ready, port, {:ok, batch}} when is_port(port) ->
        {:noreply, dispatch_orphan_reaps(port, state, batch)}

      {:ready, port, {:error, _reason}} when is_port(port) ->
        {:noreply, maybe_schedule_sweep(state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{session_scan_task: {ref, _}} = state) do
    state = %{
      state
      | session_scan_task: nil,
        session_sweep_cursor: advance_cursor_past_shard(state.session_sweep_cursor)
    }

    {:noreply, maybe_schedule_sweep(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{worker_monitors: monitors} = state)
      when is_map_key(monitors, ref) do
    {id, monitors} = Map.pop!(monitors, ref)
    workers = Map.delete(state.workers, id)
    state = %{state | workers: workers, worker_monitors: monitors}

    state =
      if state.phase == :ready do
        %{state | current_session_dirty: true} |> maybe_schedule_sweep()
      else
        state
      end

    {:noreply, state}
  end

  def handle_info(
        {:command_timeout, token},
        %{command_timer: {_timer, token}, phase: :ready} = state
      ) do
    if commands_in_flight?(state) do
      state =
        %{state | command_timer: nil}
        |> cancel_orphan_sweep_timer()
        |> cancel_session_scan()
        |> clear_tracked_workers()

      if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)

      in_flight = map_size(state.in_flight_reaps)
      Logger.warning("Process guardian command timed out", in_flight: in_flight)

      reply_reap_waiters(state.reap_waiters, {:error, :guardian_unavailable})
      report(:command_timeout)

      {:stop, :normal,
       %{
         state
         | reap_waiters: %{},
           in_flight_reaps: %{},
           pending_reaps: [],
           sweep_in_flight: false,
           sweep_timer: nil,
           current_session_dirty: false,
           session_sweep_cursor: nil
       }}
    else
      {:noreply, %{state | command_timer: nil}}
    end
  end

  def handle_info({:boot_timeout, ref}, %{monitor: ref, phase: :booting} = state),
    do: {:noreply, retry(state, :boot_timeout)}

  def handle_info(:retry, %{phase: :backoff} = state), do: start_attempt(state)

  def handle_info({port, {:exit_status, _}}, %{port: port} = state), do: lost(state)
  def handle_info({:DOWN, ref, :port, _, _}, %{monitor: ref} = state), do: lost(state)
  def handle_info({:EXIT, port, _}, %{port: port} = state) when is_port(port), do: lost(state)
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state.port)
  end

  defp lost(%{phase: :ready} = state) do
    state =
      state
      |> cancel_command_timer()
      |> cancel_orphan_sweep_timer()
      |> cancel_session_scan()
      |> clear_tracked_workers()

    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
    reply_reap_waiters(state.reap_waiters, {:error, :guardian_unavailable})
    report(:lost)

    {:stop, :normal,
     %{
       state
       | reap_waiters: %{},
         in_flight_reaps: %{},
         pending_reaps: [],
         sweep_in_flight: false,
         sweep_timer: nil,
         current_session_dirty: false,
         session_sweep_cursor: nil
     }}
  end

  defp lost(%{phase: :booting} = state), do: {:noreply, retry(state, :boot_failed)}
  defp lost(state), do: {:noreply, state}

  defp retry(state, reason) do
    if state.timer, do: Process.cancel_timer(state.timer)

    state =
      state
      |> cancel_command_timer()
      |> cancel_orphan_sweep_timer()
      |> cancel_session_scan()
      |> clear_tracked_workers()

    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
    if state.monitor, do: Port.demonitor(state.monitor, [:flush])
    close(state.port)
    Enum.each(state.waiters, &GenServer.reply(&1, {:error, :guardian_unavailable}))
    reply_reap_waiters(state.reap_waiters, {:error, :guardian_unavailable})
    report(reason, state.retry)
    Process.send_after(self(), :retry, state.retry)

    %{
      state
      | phase: :backoff,
        port: nil,
        monitor: nil,
        timer: nil,
        command_timer: nil,
        sweep_timer: nil,
        orphan_sweep_timer: nil,
        session_scan_task: nil,
        session_sweep_cursor: nil,
        current_session_dirty: false,
        sweep_in_flight: false,
        dead_sessions_pending: false,
        pending_reaps: [],
        in_flight_reaps: %{},
        reap_seq: 0,
        sweep_interval: state.sweep_min,
        reap_waiters: %{},
        waiters: [],
        retry: min(state.retry * 2, @retry_max)
    }
  end

  defp dispatch_sweep(port, state) do
    sent_sweep? =
      if state.dead_sessions_pending and not state.sweep_in_flight do
        send_port_command(port, "SWEEP\n")
      else
        false
      end

    slots = max(@max_in_flight_reaps - map_size(state.in_flight_reaps), 0)
    batch_size = min(@reaps_per_sweep, slots)
    {batch, rest} = Enum.split(state.pending_reaps, batch_size)
    init = {state.in_flight_reaps, state.reap_seq, []}

    {in_flight, seq, unsent} =
      Enum.reduce(batch, init, fn id, {acc, cur_seq, failed} ->
        if send_port_command(port, "REAP #{id}\n") do
          notify_warm_reap(state, id)
          next_seq = cur_seq + 1
          {Map.put(acc, id, %{kind: :retry, seq: next_seq}), next_seq, failed}
        else
          {acc, cur_seq, [id | failed]}
        end
      end)

    pending = Enum.reverse(unsent, rest)

    state =
      %{
        state
        | in_flight_reaps: in_flight,
          reap_seq: seq,
          pending_reaps: pending,
          sweep_in_flight: state.sweep_in_flight or sent_sweep?
      }
      |> ensure_command_timer()

    state =
      if state.current_session_dirty do
        start_session_scan(state)
      else
        state
      end

    idle? = not sent_sweep? and map_size(state.in_flight_reaps) == 0

    if idle? and is_nil(state.session_scan_task) and sweep_needed?(state) do
      maybe_schedule_sweep(state)
    else
      state
    end
  end

  defp dispatch_orphan_reaps(_port, state, []) do
    state = %{state | current_session_dirty: false, session_sweep_cursor: nil}
    settle_sweep_timer(state)
  end

  defp dispatch_orphan_reaps(port, state, batch) do
    slots = max(@max_in_flight_reaps - map_size(state.in_flight_reaps), 0)
    limit = min(@reaps_per_sweep, slots)
    init = {state.in_flight_reaps, state.reap_seq, state.session_sweep_cursor}

    {in_flight, seq, cursor} =
      batch
      |> Enum.take(limit)
      |> Enum.reduce(init, fn id, {acc, cur_seq, cur_cursor} ->
        tracked? = Map.has_key?(acc, id) or id in state.pending_reaps
        eligible? = not active_worker?(state, id) and not tracked?

        if eligible? and send_port_command(port, "REAP #{id}\n") do
          notify_warm_reap(state, id)
          next_seq = cur_seq + 1
          {Map.put(acc, id, %{kind: :sweep, seq: next_seq}), next_seq, id}
        else
          {acc, cur_seq, cur_cursor}
        end
      end)

    %{
      state
      | in_flight_reaps: in_flight,
        reap_seq: seq,
        session_sweep_cursor: cursor,
        current_session_dirty: true
    }
    |> ensure_command_timer()
    |> maybe_schedule_sweep()
  end

  defp start_session_scan(%{phase: :ready, dir: dir, session_scan_task: nil} = state)
       when is_binary(dir) do
    slots = max(@max_in_flight_reaps - map_size(state.in_flight_reaps), 0)
    limit = min(@reaps_per_sweep, slots)

    if limit == 0 do
      state
    else
      owner = self()
      cursor = state.session_sweep_cursor
      max_heap = state.scan_max_heap_size
      live_workers = for {id, {pid, _ref}} <- state.workers, Process.alive?(pid), do: id

      skip_ids =
        MapSet.new(live_workers ++ Map.keys(state.in_flight_reaps) ++ state.pending_reaps)

      case Task.Supervisor.start_child(AB.Process.Tasks, fn ->
             Process.flag(:max_heap_size, %{size: max_heap, kill: true, error_logger: false})
             Process.set_label(:ab_process_session_scan)

             receive do
               {:run, ref} ->
                 send(owner, {ref, scan_orphaned_leases(dir, skip_ids, cursor, limit)})
             after
               2_000 -> :ok
             end
           end) do
        {:ok, pid} ->
          ref = Process.monitor(pid)
          send(pid, {:run, ref})
          %{state | session_scan_task: {ref, pid}}

        {:error, _reason} ->
          state
      end
    end
  catch
    :exit, _ -> state
  end

  defp start_session_scan(state), do: state

  defp scan_orphaned_leases(dir, skip_ids, cursor, limit) do
    plan = shard_scan_plan(cursor)

    {batch, last_error} =
      Enum.reduce_while(plan, {[], nil}, fn {shard, mode}, {acc, err} ->
        need = limit - length(acc)

        if need <= 0 do
          {:halt, {acc, err}}
        else
          case scan_shard(dir, shard, mode, cursor, skip_ids, need) do
            {:ok, found} -> {:cont, {acc ++ found, err}}
            {:error, reason} -> {:cont, {acc, err || reason}}
          end
        end
      end)

    cond do
      batch != [] -> {:ok, batch}
      not is_nil(last_error) -> {:error, last_error}
      true -> {:ok, []}
    end
  end

  defp shard_scan_plan(nil), do: Enum.map(@hex_shards, &{&1, :all})

  defp shard_scan_plan(<<start_shard::binary-size(2), _rest::binary>>) do
    {before, from_start} = Enum.split_while(@hex_shards, &(&1 < start_shard))

    case from_start do
      [^start_shard | after_start] ->
        [{start_shard, :after}] ++
          Enum.map(after_start, &{&1, :all}) ++
          Enum.map(before, &{&1, :all}) ++
          [{start_shard, :up_to}]

      _ ->
        Enum.map(@hex_shards, &{&1, :all})
    end
  end

  defp shard_scan_plan(_cursor), do: Enum.map(@hex_shards, &{&1, :all})

  defp scan_shard(dir, shard, mode, cursor, skip_ids, need) do
    case File.ls(Path.join(dir, shard)) do
      {:ok, entries} ->
        found =
          entries
          |> Stream.flat_map(&lease_id_from_name/1)
          |> Stream.filter(&shard_entry_matches?(&1, shard, mode, cursor, skip_ids))
          |> Enum.reduce([], &insert_bounded_min(&2, &1, need))

        {:ok, found}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp shard_entry_matches?(id, shard, mode, cursor, skip_ids) do
    binary_part(id, 0, 2) == shard and
      not MapSet.member?(skip_ids, id) and
      case mode do
        :all -> true
        :after -> id > cursor
        :up_to -> id <= cursor
      end
  end

  defp advance_cursor_past_shard(nil), do: "00" <> String.duplicate("f", 30)

  defp advance_cursor_past_shard(<<shard::binary-size(2), _rest::binary>>) do
    if shard == "ff", do: nil, else: shard <> String.duplicate("f", 30)
  end

  defp advance_cursor_past_shard(_cursor), do: nil

  defp lease_id_from_name(name) do
    case Regex.run(~r/\Ar-([0-9a-f]{32})(?:\.(?:child|done))?\z/, name) do
      [_, id] -> [id]
      _ -> []
    end
  end

  defp insert_bounded_min(list, id, limit) do
    cond do
      id in list -> list
      length(list) < limit -> Enum.sort([id | list])
      id < List.last(list) -> [id | list] |> Enum.sort() |> Enum.take(limit)
      true -> list
    end
  end

  defp active_worker?(state, id) do
    case Map.fetch(state.workers, id) do
      {:ok, {pid, _ref}} -> Process.alive?(pid)
      :error -> false
    end
  end

  defp remove_tracked_worker(state, id) do
    case Map.pop(state.workers, id) do
      {{_pid, ref}, workers} ->
        Process.demonitor(ref, [:flush])
        %{state | workers: workers, worker_monitors: Map.delete(state.worker_monitors, ref)}

      {nil, _workers} ->
        state
    end
  end

  defp clear_tracked_workers(state) do
    Enum.each(state.worker_monitors, fn {ref, _id} -> Process.demonitor(ref, [:flush]) end)
    %{state | workers: %{}, worker_monitors: %{}}
  end

  defp fail_skipped_reaps(state, seq) do
    {skipped, kept} =
      Enum.split_with(state.in_flight_reaps, fn {_id, entry} -> entry.seq < seq end)

    if skipped == [] do
      state
    else
      Enum.reduce(skipped, %{state | in_flight_reaps: Map.new(kept)}, fn {id, entry}, acc ->
        {waiters, remaining} = Map.pop(acc.reap_waiters, id, [])
        acc = %{acc | reap_waiters: remaining}
        {reply, acc} = requeue_failed_reap(acc, id, entry.kind)
        reply_live_waiters(waiters, reply)
        acc
      end)
    end
  end

  defp requeue_failed_reap(state, _id, :sweep) do
    state = %{state | current_session_dirty: true}
    {{:error, :pending}, maybe_schedule_sweep(state)}
  end

  defp requeue_failed_reap(state, id, kind) do
    case enqueue_pending_reap(state, id, kind == :initial) do
      {:ok, state} -> {{:error, :pending}, state}
      {:error, :reap_queue_full, state} -> {{:error, :reap_queue_full}, state}
    end
  end

  defp queue_or_overflow(state, id, reset_backoff?, fallback_error) do
    case enqueue_pending_reap(state, id, reset_backoff?) do
      {:ok, state} -> {{:error, fallback_error}, state}
      {:error, :reap_queue_full, state} -> {{:error, :reap_queue_full}, state}
    end
  end

  defp enqueue_pending_reap(state, id, reset_backoff?) do
    cond do
      id in state.pending_reaps ->
        {:ok, schedule_after_enqueue(state, reset_backoff?)}

      length(state.pending_reaps) < state.max_pending_reaps ->
        state = %{state | pending_reaps: state.pending_reaps ++ [id]}
        {:ok, schedule_after_enqueue(state, reset_backoff?)}

      true ->
        report_overflow(id, state.max_pending_reaps)
        state = %{state | current_session_dirty: true}
        {:error, :reap_queue_full, schedule_after_enqueue(state, reset_backoff?)}
    end
  end

  defp schedule_after_enqueue(%{phase: phase} = state, _reset_backoff?) when phase != :ready,
    do: state

  defp schedule_after_enqueue(state, true) do
    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
    maybe_schedule_sweep(%{state | sweep_timer: nil, sweep_interval: state.sweep_min})
  end

  defp schedule_after_enqueue(state, false), do: maybe_schedule_sweep(state)

  defp commands_in_flight?(state) do
    state.sweep_in_flight or map_size(state.in_flight_reaps) > 0
  end

  defp ensure_command_timer(%{command_timer: nil, phase: :ready} = state) do
    if commands_in_flight?(state) do
      token = make_ref()
      timer = Process.send_after(self(), {:command_timeout, token}, state.reap_timeout)
      %{state | command_timer: {timer, token}}
    else
      state
    end
  end

  defp ensure_command_timer(state), do: state

  defp refresh_command_timer(state) do
    state
    |> cancel_command_timer()
    |> ensure_command_timer()
  end

  defp cancel_command_timer(%{command_timer: nil} = state), do: state

  defp cancel_command_timer(%{command_timer: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    %{state | command_timer: nil}
  end

  defp ensure_orphan_sweep_timer(
         %{phase: :ready, orphan_sweep_timer: nil, orphan_sweep_interval: interval} = state
       )
       when is_integer(interval) and interval > 0 do
    timer = Process.send_after(self(), :orphan_sweep, interval)
    %{state | orphan_sweep_timer: timer}
  end

  defp ensure_orphan_sweep_timer(state), do: state

  defp cancel_orphan_sweep_timer(%{orphan_sweep_timer: nil} = state), do: state

  defp cancel_orphan_sweep_timer(%{orphan_sweep_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | orphan_sweep_timer: nil}
  end

  defp cancel_session_scan(%{session_scan_task: nil} = state), do: state

  defp cancel_session_scan(%{session_scan_task: {ref, _pid}} = state) do
    Process.demonitor(ref, [:flush])
    %{state | session_scan_task: nil}
  end

  defp prune_reap_waiters(%{reap_waiters: waiters} = state) when map_size(waiters) == 0,
    do: state

  defp prune_reap_waiters(state) do
    now = System.monotonic_time(:millisecond)

    pruned =
      Enum.reduce(state.reap_waiters, %{}, fn {id, entries}, acc ->
        case Enum.filter(entries, &waiter_alive?(&1, now)) do
          [] -> acc
          live -> Map.put(acc, id, live)
        end
      end)

    %{state | reap_waiters: pruned}
  end

  defp waiter_alive?({{pid, _tag}, deadline}, now) do
    now < deadline and (node(pid) != node() or Process.alive?(pid))
  end

  defp add_reap_waiter(state, id, from, caller_timeout) do
    existing = Map.get(state.reap_waiters, id, [])
    total = Enum.reduce(state.reap_waiters, 0, fn {_k, list}, acc -> acc + length(list) end)

    if length(existing) < @max_reap_waiters_per_id and total < @max_reap_waiters do
      deadline = System.monotonic_time(:millisecond) + caller_timeout
      waiters = Map.put(state.reap_waiters, id, [{from, deadline} | existing])
      {:ok, %{state | reap_waiters: waiters}}
    else
      {:error, :overloaded}
    end
  end

  defp settle_sweep_timer(state) do
    cond do
      sweep_needed?(state) ->
        maybe_schedule_sweep(state)

      map_size(state.in_flight_reaps) == 0 ->
        if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
        %{state | sweep_timer: nil, sweep_interval: state.sweep_min}

      true ->
        state
    end
  end

  defp sweep_needed?(state) do
    state.dead_sessions_pending or state.pending_reaps != [] or state.current_session_dirty
  end

  defp valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[0-9a-f]{32}\z/, id)

  defp notify_warm_reap(%{windows_backend: :warm}, id) do
    if launcher = Process.whereis(AB.Process.Launcher),
      do: send(launcher, {:reap_warm_job, self(), id})
  end

  defp notify_warm_reap(_state, _id), do: :ok

  defp send_port_command(port, command) do
    Port.command(port, command, [:nosuspend])
  rescue
    ArgumentError -> false
  end

  defp reply_live_waiters(entries, reply) do
    now = System.monotonic_time(:millisecond)

    Enum.each(entries, fn {from, deadline} ->
      {pid, _tag} = from

      if now <= deadline and (node(pid) != node() or Process.alive?(pid)) do
        GenServer.reply(from, reply)
      end
    end)
  end

  defp reply_reap_waiters(reap_waiters, reply) do
    Enum.each(reap_waiters, fn {_id, entries} ->
      reply_live_waiters(entries, reply)
    end)
  end

  defp maybe_schedule_sweep(%{phase: :ready, sweep_timer: nil} = state) do
    if sweep_needed?(state) do
      timer = Process.send_after(self(), :sweep, state.sweep_interval)
      %{state | sweep_timer: timer}
    else
      state
    end
  end

  defp maybe_schedule_sweep(state), do: state

  defp session_value(%{dir: dir, helper: {:ok, helper}} = state),
    do: %{dir: dir, helper: helper, guardian: self(), windows_backend: state.windows_backend}

  defp close(port) when is_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close(nil), do: :ok

  defp report_overflow(id, limit) do
    :telemetry.execute([:ab, :process, :guardian], %{count: 1, retry_ms: 0}, %{
      outcome: :reap_queue_overflow,
      guardian: self(),
      job_id: id,
      limit: limit
    })

    Logger.warning("Process guardian reap queue full", job_id: id, limit: limit)
  end

  defp report(outcome, retry_ms \\ 0) do
    :telemetry.execute([:ab, :process, :guardian], %{count: 1, retry_ms: retry_ms}, %{
      outcome: outcome,
      guardian: self()
    })

    Logger.debug("Process guardian state changed", outcome: outcome)
  end
end
