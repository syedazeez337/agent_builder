defmodule AB.Bench.Admission do
  @moduledoc false

  use GenServer

  require Logger

  alias AB.Bench.{State, Watcher, Workspace}

  @max_heap_words 8_388_608
  @max_admission_queue_len 32
  # Reserve one slot for at most one winning caller's timeout cancellation cast.
  @max_acquire_queue_len @max_admission_queue_len - 1
  @max_workspace_cleanups 8
  @max_pending_handles 8
  @max_pending_workspaces @max_workspace_cleanups
  @call_timeout 5_000
  @cleanup_timeout 12_000
  @cleanup_start_timeout 500
  @handle_wait_timeout 5_000
  @retry_delay_ms 150
  @retained_initial_backoff_ms 5_000
  @retained_max_backoff_ms 60_000
  @registry_retry_ms 10
  @max_workspace_attempts 5

  @type lease :: reference()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, timeout: @call_timeout)
  end

  @spec acquire(pos_integer()) ::
          {:ok, lease()}
          | {:error, :overloaded | :cleanup_backlog | :timeout | :worker_unavailable}
  def acquire(timeout_ms \\ @call_timeout) when is_integer(timeout_ms) and timeout_ms > 0 do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    acquire_until(deadline_ms, :timeout)
  end

  defp acquire_until(deadline_ms, on_expiry) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        remaining = max(deadline_ms - System.monotonic_time(:millisecond), 0)

        if remaining == 0 do
          {:error, on_expiry}
        else
          case do_acquire(pid, deadline_ms, remaining) do
            {:error, :registry_unavailable} -> retry_acquire(deadline_ms)
            other -> other
          end
        end

      nil ->
        {:error, :worker_unavailable}
    end
  end

  defp retry_acquire(deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining > 0 do
      wait = min(@registry_retry_ms, remaining)

      receive do
      after
        wait ->
          if System.monotonic_time(:millisecond) < deadline_ms do
            acquire_until(deadline_ms, :worker_unavailable)
          else
            {:error, :worker_unavailable}
          end
      end
    else
      {:error, :worker_unavailable}
    end
  end

  defp do_acquire(pid, deadline_ms, timeout_ms) do
    if cleanup_backlog_full?() do
      {:error, :cleanup_backlog}
    else
      lease = make_ref()
      ticket = :atomics.new(1, signed: true)
      caller = self()

      send_result =
        case State.claim_slot(:admission, pid, @max_acquire_queue_len) do
          {:ok, slot} ->
            try do
              with {:ok, in_flight} <- State.count_slots(:admission, pid),
                   {:message_queue_len, len} <- Process.info(pid, :message_queue_len) do
                if len + in_flight <= @max_acquire_queue_len do
                  req = {:acquire, caller, lease, deadline_ms, ticket}
                  {:ok, :gen_server.send_request(pid, req)}
                else
                  {:error, :overloaded}
                end
              else
                _ -> {:error, :worker_unavailable}
              end
            after
              State.release_slot(:admission, slot, pid, caller)
            end

          :full ->
            {:error, :overloaded}

          :unavailable ->
            {:error, :worker_unavailable}
        end

      case send_result do
        {:ok, req_id} -> await_acquire_response(pid, req_id, lease, ticket, timeout_ms)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp await_acquire_response(pid, req_id, lease, ticket, timeout_ms) do
    case :gen_server.receive_response(req_id, timeout_ms) do
      {:reply, reply} ->
        reply

      :timeout ->
        # Transition ticket 0 -> 2 so a stalled Admission never grants this
        # lease later, without enqueueing a cancellation cast. Only send a cast
        # if Admission already won 0 -> 1 in the final microsecond.
        if :atomics.compare_exchange(ticket, 1, 0, 2) == 1 do
          GenServer.cast(pid, {:cancel_acquire, self(), lease})
        end

        {:error, :timeout}

      {:error, _reason} ->
        {:error, :worker_unavailable}
    end
  end

  @spec valid_lease?(pid(), lease()) :: boolean()
  def valid_lease?(caller, lease) when is_pid(caller) and is_reference(lease) do
    case Registry.lookup(AB.Bench.Registry, :run) do
      [{_pid, {^caller, ^lease}}] -> true
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @spec reserve_workspace(lease(), Path.t(), pos_integer()) ::
          :ok | {:error, :timeout | :worker_unavailable | :invalid_lease}
  def reserve_workspace(lease, path, timeout_ms \\ @call_timeout)
      when is_reference(lease) and is_binary(path) and is_integer(timeout_ms) and timeout_ms > 0 do
    do_register_workspace(:reserve_workspace, lease, path, timeout_ms)
  end

  @spec register_workspace(lease(), Path.t(), pos_integer()) ::
          :ok | {:error, :timeout | :worker_unavailable | :invalid_lease}
  def register_workspace(lease, path, timeout_ms \\ @call_timeout)
      when is_reference(lease) and is_binary(path) and is_integer(timeout_ms) and timeout_ms > 0 do
    do_register_workspace(:register_workspace, lease, path, timeout_ms)
  end

  defp do_register_workspace(tag, lease, path, timeout_ms) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms

    try do
      GenServer.call(__MODULE__, {tag, self(), lease, path, deadline_ms}, timeout_ms)
    catch
      :exit, {:timeout, _} ->
        GenServer.cast(__MODULE__, {:cancel_register_workspace, self(), lease})
        {:error, :timeout}

      :exit, _reason ->
        {:error, :worker_unavailable}
    end
  end

  @spec clear_workspace(lease()) :: :ok
  def clear_workspace(lease) when is_reference(lease) do
    _ = State.delete_workspace(lease)
    _ = safe_call({:clear_workspace, self(), lease}, :ok)
    :ok
  end

  @spec release(lease()) :: :ok
  def release(lease) when is_reference(lease) do
    # Persist the release transition in Supervisor-owned ETS before calling
    # Admission so a crash while :release is queued cannot strand the workspace.
    _ = State.release_workspace(lease, self())
    _ = safe_call({:release, self(), lease}, :ok)
    :ok
  end

  @impl GenServer
  def init([]) do
    Process.set_label({:ab, :bench_admission, nil})
    Logger.metadata(rung: 19)
    Process.flag(:message_queue_data, :off_heap)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      include_shared_binaries: true,
      kill: true,
      error_logger: true
    })

    state = %{
      holder: nil,
      lease: nil,
      monitor: nil,
      active_workspace_mons: %{},
      cleanups: %{},
      cleanup_mons: %{},
      pending_starts: %{},
      reqids: :gen_server.reqids_new(),
      retry_timer: nil,
      retained_due: %{},
      retained_timer: nil,
      retained_token: nil
    }

    {:ok, state, {:continue, :sweep_dead}}
  end

  @impl GenServer
  def handle_continue(:sweep_dead, state) do
    {:noreply, reconcile_workspaces(state)}
  end

  @impl GenServer
  def handle_call({:acquire, caller, lease, deadline_ms, ticket}, _from, %{holder: nil} = state) do
    cond do
      System.monotonic_time(:millisecond) >= deadline_ms ->
        {:reply, {:error, :timeout}, state}

      not Process.alive?(caller) ->
        {:reply, {:error, :worker_unavailable}, state}

      cleanup_backlog_full?() ->
        {:reply, {:error, :cleanup_backlog}, state}

      :atomics.compare_exchange(ticket, 1, 0, 1) != :ok ->
        {:reply, {:error, :timeout}, state}

      true ->
        case register_run(caller, lease) do
          :ok ->
            mon = Process.monitor(caller)
            next = %{state | holder: caller, lease: lease, monitor: mon}
            {:reply, {:ok, lease}, next}

          {:error, reason} ->
            :atomics.put(ticket, 1, 2)
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:acquire, _caller, _lease, deadline_ms, _ticket}, _from, state) do
    if System.monotonic_time(:millisecond) >= deadline_ms do
      {:reply, {:error, :timeout}, state}
    else
      {:reply, {:error, :overloaded}, state}
    end
  end

  def handle_call(
        {tag, caller, lease, path, deadline_ms},
        _from,
        %{holder: caller, lease: lease} = state
      )
      when tag in [:register_workspace, :reserve_workspace] do
    if System.monotonic_time(:millisecond) >= deadline_ms do
      {:reply, {:error, :timeout}, state}
    else
      status = if tag == :reserve_workspace, do: :reserved, else: :active
      State.put_workspace(lease, caller, path, status)
      {:reply, :ok, state}
    end
  end

  def handle_call({tag, _caller, _lease, _path, _deadline_ms}, _from, state)
      when tag in [:register_workspace, :reserve_workspace] do
    {:reply, {:error, :invalid_lease}, state}
  end

  def handle_call(
        {:clear_workspace, caller, lease},
        _from,
        %{holder: caller, lease: lease} = state
      ) do
    State.delete_workspace(lease)
    {:reply, :ok, state}
  end

  def handle_call({:clear_workspace, caller, lease}, _from, state) do
    {:reply, :ok, drop_active_workspace_monitor(state, caller, lease)}
  end

  def handle_call({:release, caller, lease}, _from, %{holder: caller, lease: lease} = state) do
    # If the workspace record is still present on release, normal cleanup failed;
    # transition it to :pending_cleanup (unless handle close permanently failed).
    {:reply, :ok, clear_holder(state, true)}
  end

  def handle_call({:release, caller, lease}, _from, state) do
    # After an Admission restart, the active caller's lease is no longer in
    # state.lease but its workspace is tracked in ETS and active_workspace_mons.
    next = drop_active_workspace_monitor(state, caller, lease)

    case State.get_workspace(lease) do
      {^caller, _path, _status, _attempts} ->
        {:reply, :ok, trigger_workspace_cleanup(next, lease)}

      _ ->
        {:reply, :ok, next}
    end
  end

  def handle_call(_unknown, _from, state) do
    {:reply, {:error, :unknown_call}, state}
  end

  @impl GenServer
  def handle_cast({:cancel_acquire, caller, lease}, %{holder: caller, lease: lease} = state) do
    {:noreply, clear_holder(state, true)}
  end

  def handle_cast({:cancel_acquire, _caller, _lease}, state) do
    {:noreply, state}
  end

  def handle_cast({:cancel_register_workspace, caller, lease}, state) do
    case State.get_workspace(lease) do
      {^caller, _path, status, _attempts} when status in [:reserved, :active] ->
        State.delete_workspace(lease)

      _ ->
        :ok
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{monitor: mon} = state) do
    {:noreply, clear_holder(state, true)}
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    cond do
      Map.has_key?(state.cleanup_mons, mon) ->
        {:noreply, finish_workspace_cleanup(state, mon, reason)}

      Map.has_key?(state.active_workspace_mons, mon) ->
        {{lease, _caller}, active_mons} = Map.pop!(state.active_workspace_mons, mon)
        next = %{state | active_workspace_mons: active_mons}
        {:noreply, trigger_workspace_cleanup(next, lease)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:start_timeout, lease, token}, state) do
    case Map.get(state.pending_starts, lease) do
      %{token: ^token, mode: :retained} ->
        next = %{state | pending_starts: Map.delete(state.pending_starts, lease)}
        {:noreply, handle_retained_attempt_failed(next, lease)}

      %{token: ^token} ->
        next = %{state | pending_starts: Map.delete(state.pending_starts, lease)}
        {:noreply, handle_workspace_attempt_failed(next, lease)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:workspace_cleanup_deferred, lease, token}, state) do
    cond do
      match?(%{token: ^token}, Map.get(state.cleanups, lease)) ->
        cleanups = Map.update!(state.cleanups, lease, &%{&1 | deferred: true})
        {:noreply, %{state | cleanups: cleanups}}

      match?(%{token: ^token}, Map.get(state.pending_starts, lease)) ->
        pending = Map.update!(state.pending_starts, lease, &%{&1 | deferred: true})
        {:noreply, %{state | pending_starts: pending}}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:schedule_retained, lease}, state) when is_reference(lease) do
    {:noreply, schedule_existing_retained(state, lease)}
  end

  def handle_info(:retry_retained, state) do
    {:noreply, sweep_retained_workspaces(state, true)}
  end

  def handle_info({:retry_retained, token}, %{retained_token: token} = state) do
    next = %{state | retained_timer: nil, retained_token: nil}
    {:noreply, sweep_retained_workspaces(next, false)}
  end

  def handle_info({:retry_retained, _stale_token}, state) do
    {:noreply, state}
  end

  def handle_info(:retry_cleanups, state) do
    {:noreply, sweep_pending_workspaces(%{state | retry_timer: nil})}
  end

  def handle_info(msg, state) do
    case :gen_server.check_response(msg, state.reqids, true) do
      {{:reply, {:ok, pid}}, {:start_workspace_cleanup, lease, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, lease, token, {:ok, pid})}

      {{:reply, other}, {:start_workspace_cleanup, lease, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, lease, token, other)}

      {{:error, _reason}, {:start_workspace_cleanup, lease, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, lease, token, :error)}

      _ ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.monitor, do: Process.demonitor(state.monitor, [:flush])
    safe_unregister()
    :ok
  end

  defp register_run(caller, lease) do
    case Registry.register(AB.Bench.Registry, :run, {caller, lease}) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> {:error, :overloaded}
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :registry_unavailable}
  catch
    :exit, _reason -> {:error, :registry_unavailable}
  end

  defp clear_holder(state, cleanup_workspace?) do
    if state.monitor, do: Process.demonitor(state.monitor, [:flush])
    safe_unregister()
    lease = state.lease
    next = %{state | holder: nil, lease: nil, monitor: nil}

    if cleanup_workspace? and is_reference(lease) do
      trigger_workspace_cleanup(next, lease)
    else
      next
    end
  end

  defp drop_active_workspace_monitor(state, caller, lease) do
    case Enum.find(state.active_workspace_mons, fn {_mon, {entry_lease, entry_caller}} ->
           entry_lease == lease and entry_caller == caller
         end) do
      {mon, {^lease, ^caller}} ->
        Process.demonitor(mon, [:flush])
        %{state | active_workspace_mons: Map.delete(state.active_workspace_mons, mon)}

      nil ->
        state
    end
  end

  defp trigger_workspace_cleanup(state, lease) do
    case State.mark_workspace_pending(lease) do
      :retained ->
        schedule_existing_retained(state, lease)

      :handle_close_failed ->
        retain_workspace_entry(state, lease)

      :reserved ->
        state

      {mode, _caller, path, _attempts} when mode in [:full, :empty] ->
        start_workspace_cleanup(state, lease, path, mode)

      nil ->
        state
    end
  end

  defp retain_workspace_entry(state, lease) do
    if State.retain_workspace(lease) do
      :telemetry.execute([:ab, :bench, :cleanup_failed], %{count: 1}, %{
        resource: :workspace
      })
    end

    schedule_existing_retained(state, lease)
  end

  defp schedule_existing_retained(state, lease) do
    case State.get_workspace(lease) do
      {_caller, _path, :retained, attempts} ->
        if Map.has_key?(state.retained_due, lease) do
          schedule_retained_timer(state)
        else
          schedule_retained_entry(state, lease, attempts)
        end

      _ ->
        state
    end
  end

  defp schedule_retained_entry(state, lease, attempts) do
    due_ms = System.monotonic_time(:millisecond) + retained_backoff_ms(attempts)
    next = %{state | retained_due: Map.put(state.retained_due, lease, due_ms)}
    schedule_retained_timer(next)
  end

  # Reconcile all workspace records after an Admission restart: start cleanup
  # for pending/dead owned entries, schedule backoff retries for retained
  # entries, keep close-failed records while callers are still active, drop
  # unacquired :reserved entries for dead callers without unlinking, and
  # re-monitor live callers.
  defp reconcile_workspaces(state) do
    State.list_workspaces()
    |> Enum.reduce(state, fn {lease, caller, path, status, attempts}, acc ->
      close_failed? =
        status in [:handle_close_failed, :handle_close_failed_released] or
          State.lease_close_failed?(lease)

      cond do
        status == :retained ->
          schedule_retained_entry(acc, lease, attempts)

        status == :handle_close_failed_released ->
          retain_workspace_entry(acc, lease)

        close_failed? and status in [:pending_cleanup, :pending_empty_cleanup] ->
          retain_workspace_entry(acc, lease)

        close_failed? and not Process.alive?(caller) ->
          retain_workspace_entry(acc, lease)

        close_failed? ->
          monitor_active_workspace(acc, caller, lease)

        status == :reserved and not Process.alive?(caller) ->
          if State.delete_reserved_workspace(lease),
            do: acc,
            else: trigger_workspace_cleanup(acc, lease)

        status == :reserved ->
          monitor_active_workspace(acc, caller, lease)

        status == :pending_empty_cleanup ->
          start_workspace_cleanup(acc, lease, path, :empty)

        status == :pending_cleanup ->
          start_workspace_cleanup(acc, lease, path, :full)

        not Process.alive?(caller) ->
          trigger_workspace_cleanup(acc, lease)

        true ->
          monitor_active_workspace(acc, caller, lease)
      end
    end)
  end

  defp monitor_active_workspace(state, caller, lease) do
    mon = Process.monitor(caller)
    %{state | active_workspace_mons: Map.put(state.active_workspace_mons, mon, {lease, caller})}
  end

  defp sweep_pending_workspaces(state) do
    Enum.reduce(State.list_pending_workspaces(), state, fn {lease, _caller, _path, _status, _},
                                                           acc ->
      trigger_workspace_cleanup(acc, lease)
    end)
  end

  defp sweep_pending_workspaces_except(state, excluded_lease) do
    State.list_pending_workspaces()
    |> Enum.reject(fn {lease, _caller, _path, _status, _attempts} -> lease == excluded_lease end)
    |> Enum.reduce(state, fn {lease, _caller, _path, _status, _attempts}, acc ->
      trigger_workspace_cleanup(acc, lease)
    end)
  end

  defp sweep_retained_workspaces(state, force?) do
    now_ms = System.monotonic_time(:millisecond)

    next =
      State.list_retained_workspaces()
      |> Enum.reduce(state, fn {lease, _caller, path, :retained, _attempts}, acc ->
        due_ms = Map.get(acc.retained_due, lease, now_ms)

        if force? or due_ms <= now_ms do
          start_workspace_cleanup(acc, lease, path, :retained)
        else
          %{acc | retained_due: Map.put_new(acc.retained_due, lease, due_ms)}
        end
      end)

    schedule_retained_timer(next)
  end

  defp start_workspace_cleanup(state, lease, path, mode) do
    cond do
      Map.has_key?(state.cleanups, lease) or Map.has_key?(state.pending_starts, lease) ->
        state

      map_size(state.cleanups) + map_size(state.pending_starts) >= @max_workspace_cleanups ->
        if mode == :retained do
          defer_retained_retry(state, lease)
        else
          schedule_retry(state)
        end

      true ->
        admission_pid = self()
        token = make_ref()

        {cleanup_label, timeout_ms, fun} =
          if mode == :retained do
            fun = fn -> run_retained_workspace_cleanup(lease, path) end
            {:retained_workspace, @cleanup_timeout, fun}
          else
            fun = fn -> run_workspace_cleanup(admission_pid, lease, path, mode, token) end
            {:abandoned_workspace, @cleanup_timeout + @handle_wait_timeout, fun}
          end

        case State.send_cleanup_request(
               cleanup_label,
               timeout_ms,
               fun,
               start_timeout_ms: @cleanup_start_timeout
             ) do
          {:ok, req_id} ->
            timer =
              Process.send_after(self(), {:start_timeout, lease, token}, @cleanup_start_timeout)

            label = {:start_workspace_cleanup, lease, token}
            reqids = :gen_server.reqids_add(req_id, label, state.reqids)

            pending =
              Map.put(state.pending_starts, lease, %{
                token: token,
                timer: timer,
                deferred: false,
                mode: mode
              })

            %{state | pending_starts: pending, reqids: reqids}

          {:error, :busy} when mode == :retained ->
            defer_retained_retry(state, lease)

          _ when mode == :retained ->
            handle_retained_attempt_failed(state, lease)

          _ ->
            handle_workspace_attempt_failed(state, lease)
        end
    end
  end

  defp run_retained_workspace_cleanup(lease, path) do
    # Never delete a retained workspace while any active handle or live worker of
    # this lease is still closing (#42). Retry any retained exhausted handle's
    # close/1 before removing the directory.
    if State.workspace_retained?(lease) and
         not State.has_lease_handles?(lease) and
         not State.has_live_lease_workers?(lease) do
      _ = State.retry_retained_handles(lease)

      case File.lstat(path) do
        {:error, :enoent} ->
          State.clear_retained_handles(lease)
          State.delete_workspace(lease)

        _ ->
          _ = Workspace.remove(path)

          if match?({:error, :enoent}, File.lstat(path)) do
            State.clear_retained_handles(lease)
            State.delete_workspace(lease)
          end
      end
    end

    :ok
  end

  defp run_workspace_cleanup(admission_pid, lease, path, mode, token) do
    # Scope handle cleanup strictly to this run's lease so a delayed
    # cleanup from run A can never kill run B's workers on the same caller.
    if State.lease_close_failed?(lease) do
      retain_workspace_from_task(lease)
    else
      case Watcher.await_lease_cleanups(lease, @handle_wait_timeout) do
        :ok ->
          remove_verified_workspace(lease, path, mode)

        {:error, :handle_close_failed} ->
          # Adapter handle close permanently exhausted; retain instead of unlinking now.
          retain_workspace_from_task(lease)

        {:error, :handles_pending} ->
          if State.has_lease_handles?(lease) or State.has_live_lease_workers?(lease) do
            send(admission_pid, {:workspace_cleanup_deferred, lease, token})
          end

          :ok
      end
    end
  end

  defp retain_workspace_from_task(lease) do
    if State.retain_workspace(lease) do
      :telemetry.execute([:ab, :bench, :cleanup_failed], %{count: 1}, %{
        resource: :workspace
      })
    end

    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> send(pid, {:schedule_retained, lease})
      nil -> :ok
    end

    :ok
  end

  defp remove_verified_workspace(lease, path, mode) do
    cond do
      State.lease_close_failed?(lease) ->
        retain_workspace_from_task(lease)

      State.workspace_pending_cleanup?(lease, mode) ->
        case remove_workspace_path(path, mode) do
          :ok ->
            if mode == :empty or match?({:error, :enoent}, File.lstat(path)) do
              State.delete_workspace(lease)
            end

          :preserved ->
            State.delete_workspace(lease)

          {:error, _reason} ->
            :ok
        end

      true ->
        :ok
    end
  end

  defp remove_workspace_path(path, :full), do: Workspace.remove(path)

  defp remove_workspace_path(path, :empty) do
    case Workspace.remove_empty(path) do
      :ok -> :ok
      {:error, reason} when reason in [:eexist, :enotempty, :enotdir] -> :preserved
      {:error, reason} -> {:error, reason}
    end
  end

  defp handle_start_reply(state, lease, token, reply) do
    case Map.get(state.pending_starts, lease) do
      %{token: ^token, timer: timer, deferred: deferred, mode: mode} ->
        Process.cancel_timer(timer)
        next = %{state | pending_starts: Map.delete(state.pending_starts, lease)}

        case reply do
          {:ok, pid} when is_pid(pid) ->
            mon = Process.monitor(pid)
            info = %{mon: mon, token: token, deferred: deferred, mode: mode}

            %{
              next
              | cleanups: Map.put(next.cleanups, lease, info),
                cleanup_mons: Map.put(next.cleanup_mons, mon, lease)
            }

          {:error, :max_children} when mode == :retained ->
            defer_retained_retry(next, lease)

          {:error, :max_children} ->
            schedule_retry(next)

          _ when mode == :retained ->
            handle_retained_attempt_failed(next, lease)

          _ ->
            handle_workspace_attempt_failed(next, lease)
        end

      _ ->
        state
    end
  end

  defp finish_workspace_cleanup(state, mon, reason) do
    {lease, cleanup_mons} = Map.pop!(state.cleanup_mons, mon)
    {info, cleanups} = Map.pop!(state.cleanups, lease)
    next = %{state | cleanups: cleanups, cleanup_mons: cleanup_mons}

    if info.mode == :retained do
      finish_retained_cleanup(next, lease)
    else
      finish_pending_cleanup(next, lease, info, reason)
    end
  end

  defp finish_retained_cleanup(state, lease) do
    case State.get_workspace(lease) do
      nil ->
        state
        |> drop_retained_due(lease)
        |> sweep_pending_workspaces()
        |> sweep_retained_workspaces(false)

      {_caller, _path, :retained, _attempts} ->
        state
        |> handle_retained_attempt_failed(lease)
        |> sweep_pending_workspaces()

      _ ->
        state
        |> drop_retained_due(lease)
        |> sweep_pending_workspaces()
        |> schedule_retained_timer()
    end
  end

  defp finish_pending_cleanup(state, lease, info, reason) do
    case State.get_workspace(lease) do
      nil ->
        state
        |> sweep_pending_workspaces()
        |> sweep_retained_workspaces(false)

      {_caller, _path, status, _attempts}
      when status in [:retained, :handle_close_failed, :handle_close_failed_released] ->
        state
        |> retain_workspace_entry(lease)
        |> sweep_pending_workspaces()

      {_caller, _path, _status, _attempts} ->
        cond do
          State.lease_close_failed?(lease) ->
            state
            |> retain_workspace_entry(lease)
            |> sweep_pending_workspaces()

          info.deferred and reason in [:normal, :noproc] ->
            state
            |> sweep_pending_workspaces_except(lease)
            |> schedule_retry()

          true ->
            handle_workspace_attempt_failed(state, lease)
        end
    end
  end

  defp handle_workspace_attempt_failed(state, lease) do
    attempts = State.bump_workspace_attempts(lease) || @max_workspace_attempts

    if attempts >= @max_workspace_attempts do
      Logger.debug("Workspace cleanup exhausted retries", rung: 19, attempts: attempts)
      retain_workspace_entry(state, lease)
    else
      schedule_retry(state)
    end
  end

  defp handle_retained_attempt_failed(state, lease) do
    case State.bump_workspace_attempts(lease) do
      attempts when is_integer(attempts) ->
        schedule_retained_entry(state, lease, attempts)

      nil ->
        state
        |> drop_retained_due(lease)
        |> schedule_retained_timer()
    end
  end

  defp defer_retained_retry(state, lease) do
    due_ms = System.monotonic_time(:millisecond) + @retry_delay_ms
    next = %{state | retained_due: Map.put(state.retained_due, lease, due_ms)}
    schedule_retained_timer(next)
  end

  defp drop_retained_due(state, lease) do
    %{state | retained_due: Map.delete(state.retained_due, lease)}
  end

  defp schedule_retained_timer(state) do
    if state.retained_timer, do: Process.cancel_timer(state.retained_timer)

    waiting_dues =
      for {lease, due_ms} <- state.retained_due,
          not Map.has_key?(state.cleanups, lease),
          not Map.has_key?(state.pending_starts, lease) do
        due_ms
      end

    case waiting_dues do
      [] ->
        %{state | retained_timer: nil, retained_token: nil}

      dues ->
        delay = max(Enum.min(dues) - System.monotonic_time(:millisecond), 1)
        token = make_ref()
        ref = Process.send_after(self(), {:retry_retained, token}, delay)
        %{state | retained_timer: ref, retained_token: token}
    end
  end

  defp retained_backoff_ms(attempts) do
    initial =
      Application.get_env(:ab_bench, :retained_initial_backoff_ms, @retained_initial_backoff_ms)

    max_ms = Application.get_env(:ab_bench, :retained_max_backoff_ms, @retained_max_backoff_ms)
    shift = min(max(attempts, 0), 4)
    min(initial * Bitwise.bsl(1, shift), max_ms)
  end

  defp schedule_retry(%{retry_timer: nil} = state) do
    ref = Process.send_after(self(), :retry_cleanups, @retry_delay_ms)
    %{state | retry_timer: ref}
  end

  defp schedule_retry(state), do: state

  defp cleanup_backlog_full? do
    State.handle_count() >= @max_pending_handles or
      State.workspace_count() >= @max_pending_workspaces
  end

  defp safe_unregister do
    Registry.unregister(AB.Bench.Registry, :run)
  rescue
    _ in [ArgumentError, ErlangError] -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp safe_call(message, unavailable) do
    GenServer.call(__MODULE__, message, @call_timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, unavailable}
  end
end
