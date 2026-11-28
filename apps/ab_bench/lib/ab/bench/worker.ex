defmodule AB.Bench.Worker do
  @moduledoc false

  require Logger

  alias AB.Bench.{Admission, State, Watcher}

  @default_max_heap_words 8_388_608
  @accuracy_max_heap_words 16_777_216
  @workload_max_heap_words 33_554_432
  @max_timeout 4_294_967_295
  @shutdown_wait_ms 1_000
  @cleanup_wait_ms 5_000
  @max_worker_queue_len 16

  @spec max_heap_words(atom()) :: pos_integer()
  def max_heap_words(stage) when stage in [:index, :open_file, :render_graph],
    do: @workload_max_heap_words

  def max_heap_words(:accuracy), do: @accuracy_max_heap_words
  def max_heap_words(_stage), do: @default_max_heap_words

  @spec run(atom(), String.t() | atom(), pos_integer(), (-> result), keyword()) ::
          result | {:error, atom()} | {:error, atom(), term()}
        when result: var
  def run(stage, name, timeout_ms, operation, opts \\ []) do
    started = System.monotonic_time()
    heap_words = Keyword.get(opts, :max_heap_words, max_heap_words(stage))
    max_timeout_ms = Keyword.get(opts, :max_timeout_ms, timeout_ms)
    lease = Keyword.get(opts, :lease)
    pool = Keyword.get(opts, :pool, AB.Bench.Workers)
    watch? = Keyword.get(opts, :watch, true)

    result =
      if is_integer(heap_words) and heap_words > 0 and is_integer(max_timeout_ms) and
           max_timeout_ms >= timeout_ms do
        timeouts = {timeout_ms, max_timeout_ms}
        execute(stage, name, timeouts, heap_words, lease, pool, watch?, operation)
      else
        {:error, :invalid_options}
      end

    status =
      case result do
        {:error, reason} ->
          log_worker_failure(stage, name, reason, heap_words)
          reason

        {:error, reason, _checkpoint} ->
          log_worker_failure(stage, name, reason, heap_words)
          reason

        %{status: status} ->
          status

        _ ->
          :ok
      end

    :telemetry.execute(
      [:ab, :bench, :stage],
      %{duration: System.monotonic_time() - started},
      %{stage: stage, workload: name, status: status, max_heap_words: heap_words}
    )

    result
  end

  @spec checkpoint(term(), pos_integer()) :: :ok
  def checkpoint(data, next_timeout_ms)
      when is_integer(next_timeout_ms) and next_timeout_ms > 0 do
    case Process.get(:ab_bench_worker_checkpoint_ref) do
      ref when is_reference(ref) ->
        send(ref, {ref, {:checkpoint, data, next_timeout_ms}})
        :ok

      _ ->
        :ok
    end
  end

  # Invoked by DynamicSupervisor via MFA. Skips starting if the caller already
  # died, lost its admission lease, or the deadline expired while queued.
  @spec start_task(pid(), integer(), Admission.lease() | nil, (-> any())) ::
          {:ok, pid()} | :ignore
  def start_task(caller, deadline_ms, lease, worker_fun) do
    lease_ok? = is_nil(lease) or Admission.valid_lease?(caller, lease)

    if lease_ok? and System.monotonic_time(:millisecond) < deadline_ms and Process.alive?(caller) do
      Task.start_link(worker_fun)
    else
      :ignore
    end
  end

  defp log_worker_failure(stage, name, reason, heap_words) do
    Logger.debug(
      "Benchmark worker failed",
      rung: 19,
      stage: stage,
      benchmark: name,
      reason: reason,
      max_heap_words: heap_words
    )
  end

  defp execute(stage, name, timeouts, heap_words, lease, pool, watch?, operation) do
    {timeout_ms, max_timeout_ms} = timeouts
    caller = self()
    now_ms = System.monotonic_time(:millisecond)
    deadline_ms = now_ms + timeout_ms
    max_deadline_ms = now_ms + max_timeout_ms
    ref = Process.alias()
    log_level = Logger.get_process_level(caller)
    group_leader = Process.group_leader()

    worker_fun = fn ->
      run_in_worker(
        caller,
        ref,
        deadline_ms,
        max_deadline_ms,
        lease,
        watch?,
        stage,
        name,
        heap_words,
        {log_level, group_leader},
        operation
      )
    end

    try do
      case start_worker(caller, deadline_ms, lease, pool, worker_fun) do
        {:ok, pid} ->
          await_worker(pid, ref, deadline_ms, max_deadline_ms, watch?)

        {:error, reason} ->
          {:error, reason}
      end
    after
      Process.unalias(ref)
      flush_reply(ref)
    end
  end

  defp start_worker(caller, deadline_ms, lease, pool, worker_fun) do
    case remaining_ms(deadline_ms) do
      0 ->
        {:error, :timeout}

      _remaining ->
        with {:ok, scope, pool_pid} <- resolve_pool(pool) do
          # Task.Supervisor is a DynamicSupervisor. Sending {:start_child, child}
          # directly bounds the call with the stage deadline instead of :infinity,
          # and the ETS slot gate caps queued requests if the pool stalls.
          mfa = {__MODULE__, :start_task, [caller, deadline_ms, lease, worker_fun]}
          child = {mfa, :temporary, :brutal_kill, :worker, [Task]}
          send_start_request(scope, pool_pid, child, caller, deadline_ms, lease)
        end
    end
  end

  defp resolve_pool(pool) when is_atom(pool) do
    case Process.whereis(pool) do
      pid when is_pid(pid) -> {:ok, pool, pid}
      nil -> {:error, :worker_unavailable}
    end
  end

  defp resolve_pool(pool) when is_pid(pool), do: {:ok, :worker_pool, pool}
  defp resolve_pool(_pool), do: {:error, :worker_unavailable}

  defp send_start_request(scope, pool_pid, child, caller, deadline_ms, lease) do
    send_result =
      case State.claim_slot(scope, pool_pid, @max_worker_queue_len) do
        {:ok, slot} ->
          try do
            with {:ok, in_flight} <- State.count_slots(scope, pool_pid),
                 {:message_queue_len, len} <- Process.info(pool_pid, :message_queue_len) do
              if len + in_flight <= @max_worker_queue_len do
                {:ok, :gen_server.send_request(pool_pid, {:start_child, child})}
              else
                {:error, :overloaded}
              end
            else
              _ -> {:error, :worker_unavailable}
            end
          after
            State.release_slot(scope, slot, pool_pid, caller)
          end

        :full ->
          {:error, :overloaded}

        :unavailable ->
          {:error, :worker_unavailable}
      end

    case send_result do
      {:ok, req_id} ->
        await_start_response(req_id, caller, deadline_ms, lease)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_start_response(req_id, caller, deadline_ms, lease) do
    case :gen_server.receive_response(req_id, remaining_ms(deadline_ms)) do
      {:reply, {:ok, pid}} -> {:ok, pid}
      {:reply, :ignore} -> ignore_reason(caller, deadline_ms, lease)
      {:reply, {:error, :max_children}} -> {:error, :overloaded}
      {:reply, {:error, _reason}} -> {:error, :worker_unavailable}
      :timeout -> {:error, :timeout}
      {:error, _reason} -> {:error, :worker_unavailable}
    end
  end

  defp ignore_reason(caller, deadline_ms, lease) do
    if not is_nil(lease) and not Admission.valid_lease?(caller, lease) do
      {:error, :worker_unavailable}
    else
      if System.monotonic_time(:millisecond) >= deadline_ms,
        do: {:error, :timeout},
        else: {:error, :worker_unavailable}
    end
  end

  defp await_worker(pid, ref, deadline_ms, max_deadline_ms, watch?) do
    mon = Process.monitor(pid)
    # Release the worker only after monitoring it so an immediate kill inside
    # operation cannot exit before monitor installation and surface as :noproc.
    send(pid, {:start, ref})

    try do
      await_loop(pid, mon, ref, deadline_ms, max_deadline_ms, watch?, nil)
    after
      Process.demonitor(mon, [:flush])
    end
  end

  defp await_loop(pid, mon, ref, deadline_ms, max_deadline_ms, watch?, checkpoint) do
    receive do
      {^ref, {:checkpoint, next_checkpoint, next_timeout_ms}} ->
        next_deadline =
          min(System.monotonic_time(:millisecond) + next_timeout_ms, max_deadline_ms)

        await_loop(pid, mon, ref, next_deadline, max_deadline_ms, watch?, next_checkpoint)

      {^ref, {:ok, value}} ->
        ended_us = System.monotonic_time(:microsecond)

        if watch? do
          await_down(mon, pid)
          if State.has_handle?(pid), do: _ = Watcher.await_cleanup(pid, @cleanup_wait_ms)
        end

        finalize_worker_value(checkpoint, value, ended_us)

      {:DOWN, ^mon, :process, ^pid, reason} ->
        exited_at = System.monotonic_time(:millisecond)
        ended_us = System.monotonic_time(:microsecond)

        {latest_checkpoint, latest_deadline} =
          drain_checkpoints(ref, checkpoint, deadline_ms, max_deadline_ms, exited_at)

        receive do
          {^ref, {:ok, value}} ->
            if watch? and State.has_handle?(pid),
              do: _ = Watcher.await_cleanup(pid, @cleanup_wait_ms)

            finalize_worker_value(latest_checkpoint, value, ended_us)
        after
          0 ->
            error = worker_exit_error(reason, latest_deadline, exited_at)
            if watch?, do: _ = Watcher.await_cleanup(pid, @cleanup_wait_ms)
            finalize_worker_value(latest_checkpoint, error, ended_us)
        end
    after
      remaining_ms(deadline_ms) ->
        ended_us = System.monotonic_time(:microsecond)
        Process.exit(pid, :kill)
        await_down(mon, pid)
        now_ms = System.monotonic_time(:millisecond)

        {latest_checkpoint, _latest_deadline} =
          drain_checkpoints(ref, checkpoint, deadline_ms, max_deadline_ms, now_ms)

        if watch?, do: _ = Watcher.await_cleanup(pid, @cleanup_wait_ms)
        finalize_worker_value(latest_checkpoint, {:error, :timeout}, ended_us)
    end
  end

  defp drain_checkpoints(ref, checkpoint, deadline_ms, max_deadline_ms, now_ms) do
    receive do
      {^ref, {:checkpoint, next_checkpoint, next_timeout_ms}} ->
        next_deadline = min(now_ms + next_timeout_ms, max_deadline_ms)
        drain_checkpoints(ref, next_checkpoint, next_deadline, max_deadline_ms, now_ms)
    after
      0 -> {checkpoint, deadline_ms}
    end
  end

  defp finalize_worker_value(nil, value, _ended_us), do: value

  defp finalize_worker_value(checkpoint, {:error, reason}, ended_us) when is_atom(reason),
    do: {:error, reason, {checkpoint, ended_us}}

  defp finalize_worker_value(_checkpoint, value, _ended_us), do: value

  defp run_in_worker(
         caller,
         ref,
         deadline_ms,
         max_deadline_ms,
         lease,
         watch?,
         stage,
         name,
         heap_words,
         {log_level, group_leader},
         operation
       ) do
    Process.set_label({:ab, :bench_worker, {stage, name}})

    if is_pid(group_leader) and Process.alive?(group_leader) do
      try do
        Process.group_leader(self(), group_leader)
      rescue
        ArgumentError -> :ok
      end
    end

    if log_level, do: Logger.put_process_level(self(), log_level)
    Logger.metadata(rung: 19, stage: stage, benchmark: name)
    Process.put(:ab_bench_worker_checkpoint_ref, ref)
    if watch?, do: Process.put(:ab_bench_worker_context, {caller, lease})

    watch_status =
      if watch? do
        Watcher.watch(caller, self(), max_deadline_ms, lease)
      else
        _ = :timer.kill_after(remaining_ms(max_deadline_ms) + @shutdown_wait_ms)
        :ok
      end

    case watch_status do
      :ok ->
        case await_start(caller, ref, deadline_ms) do
          :ok ->
            Process.flag(:max_heap_size, %{
              size: heap_words,
              include_shared_binaries: true,
              kill: true,
              error_logger: true
            })

            if is_reference(lease), do: State.put_worker(self(), lease)

            result =
              try do
                operation.()
              rescue
                _ -> {:error, :worker_exception}
              catch
                _, _ -> {:error, :worker_exit}
              after
                if is_reference(lease), do: State.delete_worker(self())
              end

            send(ref, {ref, {:ok, result}})

          :timeout ->
            send(ref, {ref, {:ok, {:error, :timeout}}})

          :caller_down ->
            :ok
        end

      :stop ->
        send(ref, {ref, {:ok, {:error, :worker_unavailable}}})

      {:error, reason} ->
        send(ref, {ref, {:ok, {:error, reason}}})
    end

    # Exit with :shutdown rather than :normal so ordinary linked processes
    # created before an adapter returns {:error, reason} do not outlive the worker.
    exit(:shutdown)
  end

  defp await_start(caller, ref, deadline_ms) do
    caller_mon = Process.monitor(caller)

    try do
      receive do
        {:start, ^ref} -> :ok
        {:DOWN, ^caller_mon, :process, ^caller, _reason} -> :caller_down
      after
        remaining_ms(deadline_ms) -> :timeout
      end
    after
      Process.demonitor(caller_mon, [:flush])
    end
  end

  defp worker_exit_error(:killed, deadline_ms, exited_at) do
    if exited_at >= deadline_ms,
      do: {:error, :timeout},
      else: {:error, :worker_killed}
  end

  defp worker_exit_error(_reason, _deadline_ms, _exited_at), do: {:error, :worker_exit}

  defp await_down(mon, pid) do
    receive do
      {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
    after
      @shutdown_wait_ms -> :ok
    end
  end

  defp flush_reply(ref) do
    receive do
      {^ref, _msg} -> flush_reply(ref)
    after
      0 -> :ok
    end
  end

  defp remaining_ms(deadline_ms) do
    deadline_ms
    |> Kernel.-(System.monotonic_time(:millisecond))
    |> max(0)
    |> min(@max_timeout)
  end
end
