defmodule AB.Bench.Watcher do
  @moduledoc false

  use GenServer

  require Logger

  alias AB.Bench.{Accuracy, Admission, State}

  @max_heap_words 8_388_608
  @max_timeout 4_294_967_295
  @start_timeout 5_000
  # Backstop buffer so Worker.await_worker handles the exact deadline first.
  @deadline_grace_ms 1_000
  @handle_close_timeout 4_000
  @cleanup_start_timeout 500
  @retry_delay_ms 100
  @max_cleanup_attempts 12
  @max_handle_cleanups 8
  @await_retry_ms 25

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, timeout: @start_timeout)
  end

  @spec watch(pid(), pid(), integer(), Admission.lease() | nil) ::
          :ok | :stop | {:error, :timeout | :worker_unavailable}
  def watch(caller, worker, deadline_ms, lease \\ nil) do
    case remaining_ms(deadline_ms) do
      0 ->
        {:error, :timeout}

      remaining ->
        try do
          GenServer.call(__MODULE__, {:watch, caller, worker, deadline_ms, lease}, remaining)
        catch
          :exit, {:timeout, _} -> {:error, :timeout}
          :exit, _reason -> {:error, :worker_unavailable}
        end
    end
  end

  @spec set_handle(module(), term()) :: :ok
  def set_handle(adapter, handle) when is_atom(adapter) do
    # Write directly into Supervisor-owned ETS so a Watcher crash right after
    # adapter.index/1 returns never loses the newly acquired handle. Ignore
    # calls outside a watched worker so direct unit tests never leak entries.
    case Process.get(:ab_bench_worker_context) do
      {caller, lease} when is_pid(caller) ->
        State.put_handle(self(), caller, lease, adapter, handle)

      _ ->
        :ok
    end
  end

  @spec clear_handle() :: :ok
  def clear_handle do
    _ = State.delete_handle(self())
    :ok
  end

  @spec await_cleanup(pid(), pos_integer()) ::
          :ok | {:error, :handles_pending | :handle_close_failed}
  def await_cleanup(worker, timeout_ms \\ @handle_close_timeout + 1_000)
      when is_pid(worker) and is_integer(timeout_ms) and timeout_ms > 0 do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    do_await({:await_cleanup, worker}, fn -> State.has_handle?(worker) end, deadline_ms)
  end

  @spec await_lease_cleanups(Admission.lease(), pos_integer()) ::
          :ok | {:error, :handles_pending | :handle_close_failed}
  def await_lease_cleanups(lease, timeout_ms \\ @handle_close_timeout + 1_000)
      when is_reference(lease) and is_integer(timeout_ms) and timeout_ms > 0 do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms

    do_await(
      {:await_lease_cleanups, lease},
      fn -> State.has_lease_handles?(lease) or State.has_live_lease_workers?(lease) end,
      deadline_ms
    )
  end

  defp do_await(request, still_pending?, deadline_ms) do
    case remaining_ms(deadline_ms) do
      0 ->
        {:error, :handles_pending}

      remaining ->
        try do
          case GenServer.call(__MODULE__, request, remaining) do
            :ok ->
              if still_pending?.(),
                do: retry_await(request, still_pending?, deadline_ms),
                else: :ok

            {:error, :watcher_restarting} ->
              retry_await(request, still_pending?, deadline_ms)

            {:error, :handle_close_failed} ->
              {:error, :handle_close_failed}

            {:error, _reason} ->
              {:error, :handles_pending}
          end
        catch
          :exit, {:timeout, _} ->
            # Fail closed on Watcher timeout so workspace removal never races a
            # still-running worker or an unclosed adapter handle.
            {:error, :handles_pending}

          :exit, _reason ->
            retry_await(request, still_pending?, deadline_ms)
        end
    end
  end

  defp retry_await(request, still_pending?, deadline_ms) do
    wait = min(@await_retry_ms, remaining_ms(deadline_ms))

    if wait > 0 do
      receive do
      after
        wait -> do_await(request, still_pending?, deadline_ms)
      end
    else
      {:error, :handles_pending}
    end
  end

  @impl GenServer
  def init([]) do
    Process.set_label({:ab, :bench_watcher, nil})
    Process.flag(:message_queue_data, :off_heap)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      include_shared_binaries: true,
      kill: true,
      error_logger: true
    })

    state = %{
      workers: %{},
      by_pid: %{},
      callers: %{},
      cleanups: %{},
      cleanup_mons: %{},
      pending_starts: %{},
      reqids: :gen_server.reqids_new(),
      lease_kill_mons: %{},
      worker_waiters: %{},
      lease_waiters: %{},
      retry_timer: nil,
      retry_token: nil
    }

    {:ok, state, {:continue, :sweep_dead}}
  end

  @impl GenServer
  def handle_continue(:sweep_dead, state) do
    {:noreply, sweep_dead_handles(state)}
  end

  @impl GenServer
  def handle_call({:watch, caller, worker, deadline_ms, lease}, _from, state) do
    lease_ok? = is_nil(lease) or Admission.valid_lease?(caller, lease)

    if lease_ok? and Process.alive?(caller) and Process.alive?(worker) and
         remaining_ms(deadline_ms) > 0 do
      caller_mon = Process.monitor(caller)
      worker_mon = Process.monitor(worker)
      backstop = deadline_ms + @deadline_grace_ms
      timer = :erlang.start_timer(backstop, self(), {:deadline, worker_mon}, abs: true)

      entry = %{
        worker: worker,
        caller: caller,
        lease: lease,
        caller_mon: caller_mon,
        timer: timer
      }

      next = %{
        state
        | workers: Map.put(state.workers, worker_mon, entry),
          by_pid: Map.put(state.by_pid, worker, worker_mon),
          callers: Map.put(state.callers, caller_mon, worker_mon)
      }

      {:reply, :ok, next}
    else
      {:reply, :stop, state}
    end
  end

  def handle_call({:await_cleanup, worker}, from, state) do
    state =
      case Map.get(state.by_pid, worker) do
        nil ->
          state

        worker_mon ->
          if Process.alive?(worker), do: state, else: drop_worker(state, worker_mon, false)
      end

    state = maybe_start_cleanup_for_worker(state, worker)

    if Map.has_key?(state.cleanups, worker) or Map.has_key?(state.pending_starts, worker) or
         State.has_handle?(worker) do
      waiters = Map.update(state.worker_waiters, worker, [from], &[from | &1])
      {:noreply, %{state | worker_waiters: waiters}}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:await_lease_cleanups, lease}, from, state) do
    next =
      state.workers
      |> Enum.filter(fn {_mon, entry} -> entry.lease == lease end)
      |> Enum.reduce(state, fn {worker_mon, _entry}, acc ->
        drop_worker(acc, worker_mon, true)
      end)

    next = kill_and_monitor_lease_workers(next, lease)

    next =
      Enum.reduce(State.list_lease_dead_handle_workers(lease), next, fn worker, acc ->
        maybe_start_cleanup_for_worker(acc, worker)
      end)

    cond do
      lease_has_pending_cleanups?(next, lease) ->
        {caller_pid, _tag} = from

        waiters =
          Map.update(next.lease_waiters, lease, [from], fn existing ->
            deduped =
              existing
              |> Enum.filter(fn {pid, _t} -> pid != caller_pid and Process.alive?(pid) end)
              |> Enum.take(63)

            [from | deduped]
          end)

        {:noreply, %{next | lease_waiters: waiters}}

      State.lease_close_failed?(lease) ->
        {:reply, {:error, :handle_close_failed}, next}

      true ->
        {:reply, :ok, next}
    end
  end

  def handle_call(_unknown, _from, state) do
    {:reply, {:error, :unknown_call}, state}
  end

  @impl GenServer
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.workers, mon) ->
        {:noreply, drop_worker(state, mon, false)}

      Map.has_key?(state.callers, mon) ->
        worker_mon = Map.fetch!(state.callers, mon)
        {:noreply, drop_worker(state, worker_mon, true)}

      Map.has_key?(state.cleanup_mons, mon) ->
        {:noreply, finish_cleanup(state, mon)}

      Map.has_key?(state.lease_kill_mons, mon) ->
        {{worker, lease}, rest} = Map.pop!(state.lease_kill_mons, mon)
        State.delete_worker(worker)

        next =
          %{state | lease_kill_mons: rest}
          |> maybe_start_cleanup_for_worker(worker)
          |> maybe_notify_lease_waiters(lease)

        {:noreply, next}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, _tref, {:deadline, worker_mon}}, state) do
    {:noreply, drop_worker(state, worker_mon, true)}
  end

  def handle_info({:start_timeout, worker, token}, state) do
    case Map.get(state.pending_starts, worker) do
      %{token: ^token, lease: lease} ->
        next = %{state | pending_starts: Map.delete(state.pending_starts, worker)}

        if State.cancel_handle_start(worker, token) do
          {:noreply, handle_cleanup_attempt_failed(next, worker, lease)}
        else
          # Task already activated and transitioned ETS to {:running, pid}.
          {:noreply, maybe_start_cleanup_for_worker(next, worker)}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:retry_cleanups, state) do
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)
    {:noreply, sweep_dead_handles(%{state | retry_timer: nil, retry_token: nil})}
  end

  def handle_info({:retry_cleanups, token}, %{retry_token: token} = state) do
    {:noreply, sweep_dead_handles(%{state | retry_timer: nil, retry_token: nil})}
  end

  def handle_info({:retry_cleanups, _stale_token}, state) do
    {:noreply, state}
  end

  def handle_info(msg, state) do
    case :gen_server.check_response(msg, state.reqids, true) do
      {{:reply, {:ok, pid}}, {:start_cleanup, worker, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, worker, token, {:ok, pid})}

      {{:reply, other}, {:start_cleanup, worker, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, worker, token, other)}

      {{:error, _reason}, {:start_cleanup, worker, token}, reqids} ->
        {:noreply, handle_start_reply(%{state | reqids: reqids}, worker, token, :error)}

      _ ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.workers, fn {_worker_mon, entry} ->
      Process.exit(entry.worker, :kill)
    end)

    # Reply with :watcher_restarting rather than :ok so waiting callers retry
    # against the restarted Watcher until handles are actually closed.
    Enum.each(state.worker_waiters, fn {_worker, waiters} ->
      Enum.each(waiters, &GenServer.reply(&1, {:error, :watcher_restarting}))
    end)

    Enum.each(state.lease_waiters, fn {_lease, waiters} ->
      Enum.each(waiters, &GenServer.reply(&1, {:error, :watcher_restarting}))
    end)
  end

  defp sweep_dead_handles(state) do
    Enum.reduce(State.list_dead_handle_workers(), state, fn worker, acc ->
      maybe_start_cleanup_for_worker(acc, worker)
    end)
  end

  defp sweep_dead_handles_except(state, excluded_worker) do
    State.list_dead_handle_workers()
    |> Enum.reject(&(&1 == excluded_worker))
    |> Enum.reduce(state, fn worker, acc ->
      maybe_start_cleanup_for_worker(acc, worker)
    end)
  end

  defp drop_worker(state, worker_mon, kill?) do
    case Map.pop(state.workers, worker_mon) do
      {nil, _workers} ->
        state

      {entry, workers} ->
        if kill?, do: Process.exit(entry.worker, :kill)
        Process.demonitor(worker_mon, [:flush])
        Process.demonitor(entry.caller_mon, [:flush])
        :erlang.cancel_timer(entry.timer, async: true, info: false)

        next = %{
          state
          | workers: workers,
            by_pid: Map.delete(state.by_pid, entry.worker),
            callers: Map.delete(state.callers, entry.caller_mon)
        }

        if kill? and is_reference(entry.lease) and Process.alive?(entry.worker) do
          monitor_killed_worker(next, entry.worker, entry.lease)
        else
          State.delete_worker(entry.worker)
          maybe_start_cleanup_for_worker(next, entry.worker)
        end
    end
  end

  defp kill_and_monitor_lease_workers(state, lease) do
    Enum.reduce(State.list_lease_workers(lease), state, fn worker, acc ->
      Process.exit(worker, :kill)

      if Process.alive?(worker) do
        monitor_killed_worker(acc, worker, lease)
      else
        State.delete_worker(worker)
        acc
      end
    end)
  end

  defp monitor_killed_worker(state, worker, lease) do
    already? =
      Enum.any?(state.lease_kill_mons, fn {_mon, {w, _l}} -> w == worker end)

    if already? do
      state
    else
      mon = Process.monitor(worker)
      %{state | lease_kill_mons: Map.put(state.lease_kill_mons, mon, {worker, lease})}
    end
  end

  defp maybe_start_cleanup_for_worker(state, worker) do
    if Map.has_key?(state.cleanups, worker) or Map.has_key?(state.pending_starts, worker) do
      state
    else
      # Project metadata only so Watcher never copies potentially huge adapter
      # handle terms onto its own bounded heap.
      case State.get_handle_meta(worker) do
        nil ->
          state

        {caller, lease, _attempts, cleanup_state} ->
          attach_or_start_cleanup(state, worker, caller, lease, cleanup_state)
      end
    end
  end

  defp attach_or_start_cleanup(state, worker, caller, lease, {:running, cpid}) do
    if is_pid(cpid) and Process.alive?(cpid) do
      mon = Process.monitor(cpid)

      %{
        state
        | cleanups: Map.put(state.cleanups, worker, %{mon: mon, caller: caller, lease: lease}),
          cleanup_mons: Map.put(state.cleanup_mons, mon, worker)
      }
    else
      State.clear_handle_cleanup(worker)
      request_handle_cleanup(state, worker, caller, lease)
    end
  end

  defp attach_or_start_cleanup(state, worker, caller, lease, {:starting, token}) do
    # Reclaim an orphaned :starting marker left by a crashed Watcher. If the
    # queued task already activated it, cancel_handle_start/2 returns false and
    # we re-read ETS to monitor the live task instead of starting a duplicate.
    if State.cancel_handle_start(worker, token) do
      request_handle_cleanup(state, worker, caller, lease)
    else
      maybe_start_cleanup_for_worker(state, worker)
    end
  end

  defp attach_or_start_cleanup(state, worker, caller, lease, nil) do
    request_handle_cleanup(state, worker, caller, lease)
  end

  defp request_handle_cleanup(state, worker, caller, lease) do
    if map_size(state.cleanups) + map_size(state.pending_starts) >= @max_handle_cleanups do
      schedule_retry(state)
    else
      token = make_ref()

      if State.claim_handle_start(worker, token) do
        fun = fn ->
          # Read the handle payload inside the dedicated workload-sized cleanup task
          # and keep the ETS entry until close/1 succeeds so crashes can retry.
          case State.get_handle_payload(worker) do
            {adapter, handle} ->
              if Accuracy.close(adapter, handle) == :ok do
                State.delete_handle(worker)
              end

            nil ->
              :ok
          end
        end

        case State.send_cleanup_request(
               :adapter_handle,
               @handle_close_timeout,
               fun,
               pool: AB.Bench.HandleCleanups,
               claim: {worker, token},
               start_timeout_ms: @cleanup_start_timeout
             ) do
          {:ok, req_id} ->
            timer =
              Process.send_after(self(), {:start_timeout, worker, token}, @cleanup_start_timeout)

            label = {:start_cleanup, worker, token}
            reqids = :gen_server.reqids_add(req_id, label, state.reqids)

            pending =
              Map.put(state.pending_starts, worker, %{
                token: token,
                timer: timer,
                caller: caller,
                lease: lease
              })

            %{state | pending_starts: pending, reqids: reqids}

          {:error, :busy} ->
            _ = State.cancel_handle_start(worker, token)
            schedule_retry(state)

          :error ->
            _ = State.cancel_handle_start(worker, token)
            handle_cleanup_attempt_failed(state, worker, lease)
        end
      else
        maybe_start_cleanup_for_worker(state, worker)
      end
    end
  end

  defp handle_start_reply(state, worker, token, reply) do
    case Map.get(state.pending_starts, worker) do
      %{token: ^token, timer: timer, caller: caller, lease: lease} ->
        Process.cancel_timer(timer)
        next = %{state | pending_starts: Map.delete(state.pending_starts, worker)}

        case reply do
          {:ok, pid} when is_pid(pid) ->
            mon = Process.monitor(pid)

            %{
              next
              | cleanups:
                  Map.put(next.cleanups, worker, %{mon: mon, caller: caller, lease: lease}),
                cleanup_mons: Map.put(next.cleanup_mons, mon, worker)
            }

          {:error, :max_children} ->
            # All cleanup slots are busy running active closes; defer without
            # burning close/1 attempts so this handle is never dropped unclosed.
            if State.cancel_handle_start(worker, token) do
              schedule_retry(next)
            else
              maybe_start_cleanup_for_worker(next, worker)
            end

          _ ->
            if State.cancel_handle_start(worker, token) do
              handle_cleanup_attempt_failed(next, worker, lease)
            else
              maybe_start_cleanup_for_worker(next, worker)
            end
        end

      _ ->
        # Late reply after :start_timeout. If the task somehow started and owns
        # the handle, maybe_start_cleanup_for_worker/2 will attach to it.
        case reply do
          {:ok, _pid} -> maybe_start_cleanup_for_worker(state, worker)
          _ -> state
        end
    end
  end

  defp finish_cleanup(state, mon) do
    {worker, cleanup_mons} = Map.pop!(state.cleanup_mons, mon)

    case Map.pop(state.cleanups, worker) do
      {nil, cleanups} ->
        %{state | cleanups: cleanups, cleanup_mons: cleanup_mons}

      {info, cleanups} ->
        next = %{state | cleanups: cleanups, cleanup_mons: cleanup_mons}

        case State.get_handle_meta(worker) do
          nil ->
            next
            |> notify_worker_waiters(worker, :ok)
            |> maybe_notify_lease_waiters(info.lease)
            |> sweep_dead_handles()

          {_caller, lease, _attempts, _cstate} ->
            State.clear_handle_cleanup(worker)

            next
            |> handle_cleanup_attempt_failed(worker, lease)
            |> sweep_dead_handles_except(worker)
        end
    end
  end

  defp handle_cleanup_attempt_failed(state, worker, lease) do
    attempts = State.bump_handle_attempts(worker) || @max_cleanup_attempts

    if attempts >= @max_cleanup_attempts do
      # Persist failed-lease tombstone, :handle_close_failed, and the retained
      # handle BEFORE deleting from @handles_table so Admission keeps retrying
      # close/1 on bounded backoff before unlinking the workspace (#42).
      if is_reference(lease) do
        State.record_failed_lease(lease)
        State.mark_workspace_close_failed(lease)

        case State.get_handle_payload(worker) do
          {adapter, handle} -> State.retain_handle(lease, adapter, handle)
          nil -> :ok
        end
      end

      State.delete_handle(worker)

      Logger.debug("Adapter handle cleanup exhausted retries",
        rung: 19,
        attempts: attempts
      )

      :telemetry.execute([:ab, :bench, :cleanup_failed], %{count: 1}, %{
        resource: :adapter_handle
      })

      state
      |> notify_worker_waiters(worker, {:error, :handle_close_failed})
      |> maybe_notify_lease_waiters(lease)
    else
      schedule_retry(state)
    end
  end

  defp schedule_retry(%{retry_timer: nil} = state) do
    token = make_ref()
    ref = Process.send_after(self(), {:retry_cleanups, token}, @retry_delay_ms)
    %{state | retry_timer: ref, retry_token: token}
  end

  defp schedule_retry(state), do: state

  defp notify_worker_waiters(state, worker, reply) do
    case Map.pop(state.worker_waiters, worker) do
      {nil, _waiters} ->
        state

      {waiters, rest} ->
        Enum.each(waiters, &GenServer.reply(&1, reply))
        %{state | worker_waiters: rest}
    end
  end

  defp maybe_notify_lease_waiters(state, nil), do: state

  defp maybe_notify_lease_waiters(state, lease) do
    if lease_has_pending_cleanups?(state, lease) do
      state
    else
      case Map.pop(state.lease_waiters, lease) do
        {nil, _waiters} ->
          state

        {waiters, rest} ->
          reply =
            if State.lease_close_failed?(lease), do: {:error, :handle_close_failed}, else: :ok

          Enum.each(waiters, &GenServer.reply(&1, reply))
          %{state | lease_waiters: rest}
      end
    end
  end

  defp lease_has_pending_cleanups?(state, lease) do
    Enum.any?(state.cleanups, fn {_worker, info} -> info.lease == lease end) or
      Enum.any?(state.pending_starts, fn {_worker, info} -> info.lease == lease end) or
      Enum.any?(state.lease_kill_mons, fn {_mon, {_w, entry_lease}} -> entry_lease == lease end) or
      State.has_lease_handles?(lease) or
      State.has_live_lease_workers?(lease)
  end

  defp remaining_ms(deadline_ms) do
    deadline_ms
    |> Kernel.-(System.monotonic_time(:millisecond))
    |> max(0)
    |> min(@max_timeout)
  end
end
