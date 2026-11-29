defmodule AB.Data.Schema.Isolator do
  @moduledoc false

  use GenServer

  @default_min_concurrency 4
  @default_waiter_multiplier 4
  @stats_timeout 1_000

  @type operation :: :compile | :validate

  @type run_error ::
          :timeout
          | :heap_limit_exceeded
          | :overloaded
          | {:task_crashed, term()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec default_max_concurrency() :: pos_integer()
  def default_max_concurrency do
    case Application.get_env(:ab_data, :schema_max_concurrency) do
      n when is_integer(n) and n >= 1 -> n
      _other -> max(System.schedulers_online(), @default_min_concurrency)
    end
  end

  @spec default_max_waiters(pos_integer()) :: non_neg_integer()
  def default_max_waiters(max_concurrency) do
    case Application.get_env(:ab_data, :schema_max_waiters) do
      n when is_integer(n) and n >= 0 -> n
      _other -> max_concurrency * @default_waiter_multiplier
    end
  end

  @doc "Returns active and queued jobs along with their configured limits."
  @spec stats(GenServer.server()) :: %{
          active: non_neg_integer(),
          waiters: non_neg_integer(),
          max_concurrency: pos_integer(),
          max_waiters: non_neg_integer()
        }
  def stats(isolator), do: GenServer.call(isolator, :stats, @stats_timeout)

  @spec run(GenServer.server(), operation(), pos_integer(), pos_integer(), (-> term())) ::
          term() | {:error, run_error()}
  def run(isolator, operation, timeout_ms, max_heap_words, fun)
      when operation in [:compile, :validate] and
             is_integer(timeout_ms) and timeout_ms >= 1 and
             is_integer(max_heap_words) and max_heap_words >= 1 and
             is_function(fun, 0) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    job_ref = make_ref()

    case admit(isolator, job_ref, deadline_ms, operation, max_heap_words) do
      {:ok, worker_pid, owners} ->
        execute_on_worker(job_ref, worker_pid, owners, deadline_ms, fun)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Client Helpers ---

  defp admit(isolator, job_ref, deadline_ms, operation, max_heap_words) do
    remaining = remaining_ms(deadline_ms)

    if remaining <= 0 do
      {:error, :timeout}
    else
      request = {:admit, job_ref, self(), deadline_ms, operation, max_heap_words}

      try do
        GenServer.call(isolator, request, remaining)
      catch
        :exit, {:timeout, _call} ->
          {:error, :timeout}

        :exit, {:noproc, _call} ->
          {:error, {:task_crashed, :isolator_not_started}}

        :exit, {reason, _call} ->
          {:error, {:task_crashed, reason}}
      end
    end
  end

  defp execute_on_worker(job_ref, worker_pid, owners, deadline_ms, fun) do
    if remaining_ms(deadline_ms) > 0 do
      worker_mon = Process.monitor(worker_pid)
      reply_to = Process.alias()

      try do
        send(worker_pid, {:run, job_ref, reply_to, fun})
        await_worker(job_ref, worker_pid, worker_mon, owners, deadline_ms)
      after
        Process.unalias(reply_to)
        Process.demonitor(worker_mon, [:flush])

        receive do
          {:job_result, ^job_ref, _result} -> :ok
        after
          0 -> :ok
        end
      end
    else
      Process.exit(worker_pid, :kill)
      {:error, :timeout}
    end
  end

  defp await_worker(job_ref, worker_pid, worker_mon, owners, deadline_ms) do
    remaining = remaining_ms(deadline_ms)

    receive do
      {:job_result, ^job_ref, result} ->
        result

      {:DOWN, ^worker_mon, :process, ^worker_pid, reason} ->
        {:error, worker_error(reason, remaining_ms(deadline_ms), owners)}
    after
      remaining ->
        Process.exit(worker_pid, :kill)
        {:error, :timeout}
    end
  end

  defp worker_error(_reason, 0, _owners), do: :timeout
  defp worker_error({:shutdown, :deadline}, _remaining, _owners), do: :timeout

  defp worker_error(:killed, _remaining, {isolator, task_sup}) do
    # Either link can propagate a hard kill. Registered names may already
    # point to replacement processes by the time the caller receives DOWN.
    cond do
      not Process.alive?(isolator) -> {:task_crashed, :isolator_down}
      not Process.alive?(task_sup) -> {:task_crashed, :task_supervisor_down}
      true -> :heap_limit_exceeded
    end
  end

  defp worker_error({:shutdown, :isolator_down}, _remaining, _owners),
    do: {:task_crashed, :isolator_down}

  defp worker_error(reason, _remaining, _owners), do: {:task_crashed, reason}

  defp remaining_ms(deadline_ms) do
    max(deadline_ms - System.monotonic_time(:millisecond), 0)
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init(opts) do
    Process.set_label({AB.Data.Schema, :isolator})
    Process.flag(:message_queue_data, :off_heap)
    Process.flag(:trap_exit, true)

    max_concurrency = Keyword.get(opts, :max_concurrency, default_max_concurrency())
    max_waiters = Keyword.get(opts, :max_waiters, default_max_waiters(max_concurrency))
    task_sup = Keyword.get(opts, :task_supervisor, AB.Data.TaskSupervisor)

    state = %{
      task_supervisor: task_sup,
      max_concurrency: max_concurrency,
      max_waiters: max_waiters,
      active: %{},
      waiters: :queue.new(),
      waiter_map: %{},
      waiter_count: 0,
      monitors: %{}
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       active: map_size(state.active),
       waiters: state.waiter_count,
       max_concurrency: state.max_concurrency,
       max_waiters: state.max_waiters
     }, state}
  end

  def handle_call(
        {:admit, job_ref, caller_pid, deadline_ms, operation, max_heap_words},
        from,
        state
      ) do
    remaining = remaining_ms(deadline_ms)

    cond do
      remaining <= 0 ->
        {:reply, {:error, :timeout}, state}

      map_size(state.active) < state.max_concurrency ->
        state =
          start_active_job(
            state,
            job_ref,
            from,
            caller_pid,
            nil,
            deadline_ms,
            operation,
            max_heap_words
          )

        {:noreply, state}

      state.waiter_count < state.max_waiters ->
        caller_mon = Process.monitor(caller_pid)
        timer_ref = Process.send_after(self(), {:waiter_timeout, job_ref}, remaining)

        waiter = %{
          job_ref: job_ref,
          from: from,
          caller_pid: caller_pid,
          caller_mon: caller_mon,
          deadline_ms: deadline_ms,
          timer_ref: timer_ref,
          operation: operation,
          max_heap_words: max_heap_words
        }

        state = %{
          state
          | waiters: :queue.in(job_ref, state.waiters),
            waiter_map: Map.put(state.waiter_map, job_ref, waiter),
            waiter_count: state.waiter_count + 1,
            monitors: Map.put(state.monitors, caller_mon, {:caller_waiter, job_ref})
        }

        {:noreply, state}

      true ->
        {:reply, {:error, :overloaded}, state}
    end
  end

  @impl GenServer
  def handle_info({:worker_ready, job_ref, worker_pid, task_sup}, state) do
    case Map.get(state.active, job_ref) do
      {:starting, %{from: from, deadline_ms: deadline_ms} = job} ->
        worker_mon = Process.monitor(worker_pid)
        Process.link(worker_pid)

        running =
          {:running,
           %{
             caller_mon: job.caller_mon,
             starter: job.starter,
             worker: {worker_pid, worker_mon},
             timer_ref: job.timer_ref
           }}

        state = %{
          state
          | active: Map.put(state.active, job_ref, running),
            monitors: Map.put(state.monitors, worker_mon, {:worker, job_ref})
        }

        if remaining_ms(deadline_ms) == 0 do
          GenServer.reply(from, {:error, :timeout})
          {:noreply, cancel_active_job(state, job_ref, nil)}
        else
          GenServer.reply(from, {:ok, worker_pid, {self(), task_sup}})
          {:noreply, state}
        end

      _stale ->
        Process.exit(worker_pid, :kill)
        {:noreply, state}
    end
  end

  def handle_info({:starter_failed, job_ref, reason}, state) do
    case Map.get(state.active, job_ref) do
      {:starting, %{from: from}} ->
        GenServer.reply(from, {:error, {:task_crashed, reason}})
        state = finish_active_job(state, job_ref)
        {:noreply, maybe_admit_next(state)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:job_timeout, job_ref}, state) do
    case Map.get(state.active, job_ref) do
      {phase, _job} when phase in [:starting, :running] ->
        {:noreply, cancel_active_job(state, job_ref, :timeout)}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:waiter_timeout, job_ref}, state) do
    {:noreply, drop_waiter(state, job_ref, {:error, :timeout})}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, mon_ref) do
      {{:caller_waiter, job_ref}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, drop_waiter_after_mon(state, job_ref)}

      {{:caller_active, job_ref}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, handle_caller_down(state, job_ref)}

      {{:starter, job_ref}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, handle_starter_down(state, job_ref, reason)}

      {{:worker, job_ref}, monitors} ->
        state = %{state | monitors: monitors}
        {:noreply, handle_worker_down(state, job_ref)}

      {nil, _monitors} ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    for {_job_ref, {_phase, job}} <- state.active do
      case Map.get(job, :worker) do
        {pid, _mon} -> Process.exit(pid, {:shutdown, :isolator_down})
        nil -> :ok
      end

      case Map.get(job, :starter) do
        {pid, _mon} -> Process.exit(pid, :kill)
        nil -> :ok
      end
    end

    :ok
  end

  # --- Internal State Transitions ---

  defp start_active_job(
         state,
         job_ref,
         from,
         caller_pid,
         existing_caller_mon,
         deadline_ms,
         operation,
         max_heap_words
       ) do
    remaining = remaining_ms(deadline_ms)

    if remaining <= 0 do
      state = demonitor_caller(state, existing_caller_mon)
      GenServer.reply(from, {:error, :timeout})
      maybe_admit_next(state)
    else
      {caller_mon, monitors} =
        if existing_caller_mon do
          {existing_caller_mon,
           Map.put(state.monitors, existing_caller_mon, {:caller_active, job_ref})}
        else
          mon = Process.monitor(caller_pid)
          {mon, Map.put(state.monitors, mon, {:caller_active, job_ref})}
        end

      isolator = self()
      task_sup = state.task_supervisor

      starter_fun = fn ->
        launch_worker(
          isolator,
          task_sup,
          job_ref,
          caller_pid,
          operation,
          max_heap_words,
          deadline_ms
        )
      end

      # Start without a supervisor call and monitor before the starter can exit.
      {starter_pid, starter_mon} = :proc_lib.spawn_opt(starter_fun, [:link, :monitor])
      timer_ref = Process.send_after(self(), {:job_timeout, job_ref}, remaining_ms(deadline_ms))

      job =
        {:starting,
         %{
           from: from,
           caller_mon: caller_mon,
           starter: {starter_pid, starter_mon},
           deadline_ms: deadline_ms,
           timer_ref: timer_ref
         }}

      %{
        state
        | active: Map.put(state.active, job_ref, job),
          monitors: Map.put(monitors, starter_mon, {:starter, job_ref})
      }
    end
  end

  defp launch_worker(isolator, task_sup, job_ref, caller, operation, max_heap_words, deadline_ms) do
    Process.set_label({AB.Data.Schema, :starter})
    caller_mon = Process.monitor(caller)
    isolator_mon = Process.monitor(isolator)

    starter = self()

    worker_fun = fn ->
      worker_entry(starter, isolator, job_ref, operation, max_heap_words, deadline_ms)
    end

    with task_sup_pid when is_pid(task_sup_pid) <- GenServer.whereis(task_sup),
         {:ok, worker_pid} <- start_worker(task_sup_pid, worker_fun) do
      watch_worker(
        worker_pid,
        Process.monitor(worker_pid),
        {isolator, task_sup_pid, job_ref},
        {caller_mon, isolator_mon},
        deadline_ms,
        :starting
      )
    else
      nil -> send(isolator, {:starter_failed, job_ref, :task_supervisor_not_started})
      {:error, reason} -> send(isolator, {:starter_failed, job_ref, reason})
    end
  end

  defp start_worker(task_sup, fun) do
    Task.Supervisor.start_child(task_sup, fun)
  catch
    :exit, {:noproc, _call} -> {:error, :task_supervisor_not_started}
    :exit, reason -> {:error, reason}
  end

  # Keep the launch slot until the start request returns. Killing the starter
  # cannot retract a request queued in a suspended task supervisor.
  defp watch_worker(
         worker_pid,
         worker_mon,
         {isolator, task_sup, job_ref} = job,
         {caller_mon, isolator_mon} = monitors,
         deadline_ms,
         status
       ) do
    receive do
      {:worker_ready, ^job_ref, ^worker_pid} when status == :starting ->
        # Readiness and starter DOWN reach the Isolator in signal order.
        send(isolator, {:worker_ready, job_ref, worker_pid, task_sup})
        watch_worker(worker_pid, worker_mon, job, monitors, deadline_ms, :running)

      {:DOWN, ^worker_mon, :process, ^worker_pid, reason} when status == :starting ->
        exit({:shutdown, {:worker_exit, reason, task_sup}})

      {:DOWN, ^worker_mon, :process, ^worker_pid, _reason} ->
        :ok

      {:DOWN, ^caller_mon, :process, _pid, _reason} ->
        Process.exit(worker_pid, :kill)

      {:DOWN, ^isolator_mon, :process, _pid, _reason} ->
        Process.exit(worker_pid, {:shutdown, :isolator_down})
    after
      remaining_ms(deadline_ms) -> Process.exit(worker_pid, :kill)
    end
  end

  defp worker_entry(starter, isolator, job_ref, operation, max_heap_words, deadline_ms) do
    Process.set_label({AB.Data.Schema, :isolated, operation})
    Process.flag(:max_heap_size, %{size: max_heap_words, kill: true, error_logger: false})
    check_deadline!(deadline_ms)
    isolator_mon = Process.monitor(isolator)
    starter_mon = Process.monitor(starter)
    send(starter, {:worker_ready, job_ref, self()})

    receive do
      {:run, ^job_ref, reply_to, fun} ->
        Process.demonitor(isolator_mon, [:flush])
        Process.demonitor(starter_mon, [:flush])
        check_deadline!(deadline_ms)
        result = fun.()
        check_deadline!(deadline_ms)
        send(reply_to, {:job_result, job_ref, result})
        :ok

      {:DOWN, ^isolator_mon, :process, _pid, _reason} ->
        exit({:shutdown, :isolator_down})

      {:DOWN, ^starter_mon, :process, _pid, reason} ->
        exit({:shutdown, {:launcher_down, reason}})
    after
      remaining_ms(deadline_ms) ->
        exit({:shutdown, :deadline})
    end
  end

  defp check_deadline!(deadline_ms) do
    if remaining_ms(deadline_ms) == 0, do: exit({:shutdown, :deadline})
  end

  defp cancel_active_job(state, job_ref, notify_mode) do
    case Map.get(state.active, job_ref) do
      nil ->
        state

      {:starting, job} ->
        cancel_timer(job.timer_ref)
        if notify_mode == :timeout, do: GenServer.reply(job.from, {:error, :timeout})
        enter_terminating(state, job_ref, job.caller_mon, job.starter, nil)

      {:running, job} ->
        cancel_timer(job.timer_ref)
        {worker_pid, _worker_mon} = job.worker
        Process.exit(worker_pid, :kill)
        enter_terminating(state, job_ref, job.caller_mon, job.starter, job.worker)

      {:terminating, _job} ->
        state
    end
  end

  defp enter_terminating(state, job_ref, _caller_mon, nil, nil) do
    state |> finish_active_job(job_ref) |> maybe_admit_next()
  end

  defp enter_terminating(state, job_ref, caller_mon, starter, worker) do
    term_job = {:terminating, %{caller_mon: caller_mon, starter: starter, worker: worker}}
    %{state | active: Map.put(state.active, job_ref, term_job)}
  end

  defp handle_caller_down(state, job_ref) do
    case Map.get(state.active, job_ref) do
      nil ->
        state

      {:terminating, job} ->
        %{
          state
          | active: Map.put(state.active, job_ref, {:terminating, %{job | caller_mon: nil}})
        }

      {phase, job} ->
        state = %{
          state
          | active: Map.put(state.active, job_ref, {phase, %{job | caller_mon: nil}})
        }

        cancel_active_job(state, job_ref, nil)
    end
  end

  defp handle_starter_down(state, job_ref, reason) do
    case Map.get(state.active, job_ref) do
      nil ->
        state

      {:starting, job} ->
        remaining = remaining_ms(job.deadline_ms)

        error =
          case reason do
            {:shutdown, {:worker_exit, worker_reason, task_sup}} ->
              worker_error(worker_reason, remaining, {self(), task_sup})

            _other ->
              {:task_crashed, reason}
          end

        GenServer.reply(job.from, {:error, error})
        state |> finish_active_job(job_ref) |> maybe_admit_next()

      {:running, job} ->
        %{state | active: Map.put(state.active, job_ref, {:running, %{job | starter: nil}})}

      {:terminating, %{worker: nil}} ->
        state |> finish_active_job(job_ref) |> maybe_admit_next()

      {:terminating, job} ->
        %{state | active: Map.put(state.active, job_ref, {:terminating, %{job | starter: nil}})}
    end
  end

  defp handle_worker_down(state, job_ref) do
    case Map.get(state.active, job_ref) do
      nil ->
        state

      {:running, %{starter: nil}} ->
        state |> finish_active_job(job_ref) |> maybe_admit_next()

      {:running, job} ->
        cancel_timer(job.timer_ref)
        state = demonitor_caller(state, job.caller_mon)
        enter_terminating(state, job_ref, nil, job.starter, nil)

      {:terminating, %{starter: nil}} ->
        state |> finish_active_job(job_ref) |> maybe_admit_next()

      {:terminating, job} ->
        %{state | active: Map.put(state.active, job_ref, {:terminating, %{job | worker: nil}})}

      {:starting, _job} ->
        state
    end
  end

  defp finish_active_job(state, job_ref) do
    case Map.pop(state.active, job_ref) do
      {nil, _active} ->
        state

      {{_phase, job}, active} ->
        cancel_timer(Map.get(job, :timer_ref))
        monitors = state.monitors
        monitors = demonitor_and_drop(monitors, job.caller_mon)
        monitors = demonitor_and_drop(monitors, monitor_ref(Map.get(job, :starter)))
        monitors = demonitor_and_drop(monitors, monitor_ref(Map.get(job, :worker)))
        %{state | active: active, monitors: monitors}
    end
  end

  defp monitor_ref({_pid, mon}), do: mon
  defp monitor_ref(nil), do: nil

  defp drop_waiter(state, job_ref, reply) do
    case Map.pop(state.waiter_map, job_ref) do
      {nil, _map} ->
        state

      {waiter, waiter_map} ->
        cancel_timer(waiter.timer_ref)
        monitors = demonitor_and_drop(state.monitors, waiter.caller_mon)
        if reply, do: GenServer.reply(waiter.from, reply)

        %{
          state
          | waiters: :queue.filter(&(&1 != job_ref), state.waiters),
            waiter_map: waiter_map,
            waiter_count: state.waiter_count - 1,
            monitors: monitors
        }
    end
  end

  defp drop_waiter_after_mon(state, job_ref) do
    case Map.pop(state.waiter_map, job_ref) do
      {nil, _map} ->
        state

      {waiter, waiter_map} ->
        cancel_timer(waiter.timer_ref)

        %{
          state
          | waiters: :queue.filter(&(&1 != job_ref), state.waiters),
            waiter_map: waiter_map,
            waiter_count: state.waiter_count - 1
        }
    end
  end

  defp maybe_admit_next(state) do
    if map_size(state.active) >= state.max_concurrency do
      state
    else
      case :queue.out(state.waiters) do
        {:empty, _q} ->
          state

        {{:value, job_ref}, rest} ->
          case Map.pop(state.waiter_map, job_ref) do
            {nil, _map} ->
              maybe_admit_next(%{state | waiters: rest})

            {waiter, waiter_map} ->
              cancel_timer(waiter.timer_ref)

              next_state = %{
                state
                | waiters: rest,
                  waiter_map: waiter_map,
                  waiter_count: state.waiter_count - 1
              }

              start_active_job(
                next_state,
                waiter.job_ref,
                waiter.from,
                waiter.caller_pid,
                waiter.caller_mon,
                waiter.deadline_ms,
                waiter.operation,
                waiter.max_heap_words
              )
          end
      end
    end
  end

  defp demonitor_caller(state, nil), do: state

  defp demonitor_caller(state, mon_ref) do
    %{state | monitors: demonitor_and_drop(state.monitors, mon_ref)}
  end

  defp demonitor_and_drop(monitors, nil), do: monitors

  defp demonitor_and_drop(monitors, mon_ref) do
    Process.demonitor(mon_ref, [:flush])
    Map.delete(monitors, mon_ref)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref, async: true, info: false)
end
