defmodule AB.Graph.Runner do
  @moduledoc """
  Supervised execution boundary for bounded graph layout and SVG rendering.

  Explorer callers (rung 24) should run costly or untrusted layouts through
  `AB.Graph.Runner` instead of inside LiveView or GenServer callbacks. Each job
  runs in its own worker process under a `Task.Supervisor`, with:

    * bounded concurrency: excess work is shed with `{:error, :overloaded}`
    * asynchronous startup requests whose credits stay reserved until the
      target supervisor replies or exits, even if a caller times out
    * one monotonic deadline for admission, startup and execution
    * one monitored permit per job, released only after an attached worker exits
    * a supervised guardian that kills the worker on caller or runner exit,
      including a normal exit, or when the job deadline passes
    * per-worker heap limits that count off-heap binaries
    * process labels, Logger metadata and best-effort asynchronous telemetry
  """

  use GenServer

  alias AB.Graph
  alias AB.Graph.Layout
  alias AB.Graph.Layout.Result
  alias AB.Graph.SVG
  alias AB.Graph.StartRequests
  alias AB.Graph.Telemetry
  alias AB.Graph.TelemetryDispatcher

  @default_timeout 5_000
  @default_max_heap_words 8_388_608
  # Bounds how long a caller without an explicit `:timeout` waits for admission.
  @admission_timeout 5_000
  @status_timeout 5_000
  # BEAM 32-bit unsigned millisecond timer ceiling (0xFFFFFFFF).
  @max_timeout 4_294_967_295
  # Sane caps so Process.flag(:max_heap_size, ...) and concurrency stay in range.
  @max_heap_words 1_073_741_824
  @max_concurrency 10_000
  @runner_opts [:runner, :timeout, :max_heap_words]

  @typedoc "Runner process reference."
  @type server :: GenServer.server()

  @typedoc "Runner startup options."
  @type start_opt ::
          {:name, GenServer.name()}
          | {:task_supervisor, GenServer.server()}
          | {:starter_supervisor, GenServer.server()}
          | {:max_concurrency, pos_integer()}
          | {:default_timeout, pos_integer()}
          | {:default_max_heap_words, pos_integer()}
          | {:on_telemetry, Telemetry.hook()}
          | {:label, term()}

  @typedoc "Runner counters returned by `status/2`."
  @type status :: %{active: non_neg_integer(), max_concurrency: pos_integer()}

  @doc "Returns the maximum accepted timeout in milliseconds (BEAM 32-bit timer limit)."
  @spec max_timeout() :: pos_integer()
  def max_timeout, do: @max_timeout

  @doc "Builds a `Registry` via-tuple for naming a runner without dynamic atoms."
  @spec via(term()) :: {:via, module(), {module(), {:runner, term()}}}
  def via(id), do: {:via, Registry, {AB.Graph.Registry, {:runner, id}}}

  @doc """
  Starts a runner process.

  Returns `{:error, {:invalid_option, key, value}}` for malformed options and
  `{:error, :runner_unavailable}` if the target `Registry` is not running.
  """
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ [])

  def start_link(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {gen_opts, init_opts} = Keyword.split(opts, [:name])

      with :ok <- validate_gen_opts(gen_opts),
           :ok <- validate_start_opts(init_opts) do
        try do
          GenServer.start_link(
            __MODULE__,
            init_opts,
            Keyword.put(gen_opts, :timeout, @admission_timeout)
          )
        rescue
          ArgumentError -> {:error, :runner_unavailable}
          UndefinedFunctionError -> {:error, :runner_unavailable}
        end
      end
    else
      {:error, {:invalid_options, opts}}
    end
  end

  def start_link(other), do: {:error, {:invalid_options, other}}

  @doc """
  Returns `{:ok, %{active: n, max_concurrency: m}}`.

  `active` counts reserved and live worker permits. Returns
  `{:error, :runner_unavailable}` when the runner or its `Registry` is down and
  `{:error, :timeout}` when it does not answer.
  """
  @spec status(server(), pos_integer()) :: {:ok, status()} | {:error, term()}
  def status(server \\ __MODULE__, timeout \\ @status_timeout)

  def status(server, timeout)
      when is_integer(timeout) and timeout > 0 and timeout <= @max_timeout do
    if valid_server?(server) do
      safe_call(server, :status, timeout)
    else
      {:error, {:invalid_option, :runner, server}}
    end
  end

  def status(_server, timeout), do: {:error, {:invalid_option, :timeout, timeout}}

  @doc """
  Runs `AB.Graph.layout/3` inside a supervised, heap-bounded worker with a deadline.

  Runner options (extracted before forwarding to `AB.Graph.layout/3`):

    * `:runner` - runner server (default `AB.Graph.Runner`)
    * `:timeout` - job deadline in milliseconds, measured from this call, up to
      `max_timeout/0` (default: the runner's `:default_timeout`)
    * `:max_heap_words` - per-worker heap cap in words, off-heap binaries included
  """
  @spec layout(Graph.t(), Layout.engine(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph, engine, opts \\ [])

  def layout(%Graph{} = graph, engine, opts) when is_list(opts) do
    with {:ok, runner_opts, layout_opts} <- split_opts(opts) do
      meta = graph_meta(:layout, engine, graph)
      runner = Keyword.get(runner_opts, :runner, __MODULE__)
      run(runner, meta, fn -> Graph.layout(graph, engine, layout_opts) end, runner_opts)
    end
  end

  def layout(%Graph{}, _engine, opts), do: {:error, {:invalid_options, opts}}
  def layout(other, _engine, _opts), do: {:error, {:invalid_graph, other}}

  @doc """
  Runs `AB.Graph.render_svg/3` inside a supervised, heap-bounded worker with a deadline.

  Accepts the same runner options as `layout/3`.
  """
  @spec render_svg(Graph.t(), Layout.engine(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def render_svg(graph, engine, opts \\ [])

  def render_svg(%Graph{} = graph, engine, opts) when is_list(opts) do
    with {:ok, runner_opts, render_opts} <- split_opts(opts) do
      meta = graph_meta(:render_svg, engine, graph)
      runner = Keyword.get(runner_opts, :runner, __MODULE__)
      run(runner, meta, fn -> Graph.render_svg(graph, engine, render_opts) end, runner_opts)
    end
  end

  def render_svg(%Graph{}, _engine, opts), do: {:error, {:invalid_options, opts}}
  def render_svg(other, _engine, _opts), do: {:error, {:invalid_graph, other}}

  @doc """
  Runs `AB.Graph.SVG.render/2` inside a supervised, heap-bounded worker with a deadline.

  Accepts the same runner options as `layout/3`.
  """
  @spec to_svg(Result.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def to_svg(result, opts \\ [])

  def to_svg(%Result{} = result, opts) when is_list(opts) do
    with {:ok, runner_opts, svg_opts} <- split_opts(opts) do
      meta = %{
        operation: :to_svg,
        engine: safe_layout_name(result.layout),
        node_count: safe_count(result.nodes),
        edge_count: safe_count(result.edges)
      }

      runner = Keyword.get(runner_opts, :runner, __MODULE__)
      run(runner, meta, fn -> SVG.render(result, svg_opts) end, runner_opts)
    end
  end

  def to_svg(%Result{}, opts), do: {:error, {:invalid_options, opts}}
  def to_svg(other, _opts), do: {:error, {:invalid_result, :result, other}}

  @doc """
  Executes `fun` inside a bounded supervised worker controlled by `runner`.

  `fun` must return `{:ok, value}` or `{:error, reason}`; any other value becomes
  `{:error, {:bad_return, value}}`.

  Returns `{:error, :runner_unavailable}` if `runner`, its `Registry`, its
  starter supervisor or its task supervisor is down or restarting,
  `{:error, :overloaded}` when all permits are taken, `{:error, :timeout}` when
  the deadline passes at any stage, and `{:error, {:crashed, reason}}` if the
  isolated worker exits unexpectedly.
  """
  @spec run(server(), map(), (-> {:ok, term()} | {:error, term()}), keyword()) ::
          {:ok, term()} | {:error, term()}
  def run(runner, meta, fun, opts \\ [])

  def run(runner, meta, fun, opts)
      when is_map(meta) and is_function(fun, 0) and is_list(opts) do
    started = System.monotonic_time(:millisecond)

    with :ok <- check_keyword(opts),
         :ok <- check_server(runner),
         {:ok, timeout} <-
           validate_opt_bounded_int(:timeout, Keyword.get(opts, :timeout), @max_timeout),
         {:ok, heap} <-
           validate_opt_bounded_int(
             :max_heap_words,
             Keyword.get(opts, :max_heap_words),
             @max_heap_words
           ) do
      submit(runner, meta, fun, started, timeout, heap)
    end
  end

  def run(_runner, meta, fun, opts), do: {:error, {:invalid_argument, :run, {meta, fun, opts}}}

  ## Caller side

  defp submit(runner, meta, fun, started, timeout, heap) do
    ref = Process.alias()
    admit_wait = remaining_ms(started + (timeout || @admission_timeout))

    request = %{
      ref: ref,
      started: started,
      timeout: timeout,
      heap: heap,
      meta: Map.take(meta, [:operation, :engine])
    }

    case safe_call(runner, {:reserve, request}, admit_wait) do
      {:error, :timeout} ->
        drop_alias(ref)

        TelemetryDispatcher.enqueue(
          [:ab_graph, :layout, :exception],
          %{},
          Map.put(meta, :reason, :timeout)
        )

        {:error, :timeout}

      {:error, :runner_unavailable} ->
        drop_alias(ref)

        TelemetryDispatcher.enqueue(
          [:ab_graph, :layout, :rejected],
          %{},
          Map.put(meta, :reason, :runner_unavailable)
        )

        {:error, :runner_unavailable}

      {:ok, {:ok, grant}} ->
        start_and_run(ref, grant, meta, fun)

      {:ok, {:error, :overloaded, %{active: active, hook: hook}}} ->
        drop_alias(ref)

        TelemetryDispatcher.enqueue(
          [:ab_graph, :layout, :rejected],
          %{active: active},
          Map.put(meta, :reason, :overloaded),
          hook
        )

        {:error, :overloaded}

      {:ok, {:error, reason, %{hook: hook}}} ->
        drop_alias(ref)

        TelemetryDispatcher.enqueue(
          [:ab_graph, :layout, :exception],
          %{},
          Map.put(meta, :reason, reason),
          hook
        )

        {:error, reason}
    end
  end

  defp start_and_run(ref, %{runner_pid: runner_pid, deadline: deadline, hook: hook}, meta, fun) do
    runner_mon = Process.monitor(runner_pid)

    start =
      receive do
        {^ref, {:ready, worker}} -> {:ok, worker}
        {^ref, {:start_error, reason}} -> {:error, reason}
        {:DOWN, ^runner_mon, :process, ^runner_pid, _reason} -> {:error, :runner_unavailable}
      after
        remaining_ms(deadline) -> {:error, :timeout}
      end

    case start do
      {:ok, worker} ->
        confirm_and_await(runner_pid, ref, worker, deadline, runner_mon, meta, fun, hook)

      {:error, reason} ->
        safe_cast(runner_pid, {:cancel, ref})
        Process.demonitor(runner_mon, [:flush])
        drop_alias(ref)

        if reason == :overloaded do
          TelemetryDispatcher.enqueue(
            [:ab_graph, :layout, :rejected],
            %{},
            Map.put(meta, :reason, reason),
            hook
          )
        else
          emit_exception(System.monotonic_time(), meta, reason, hook)
        end

        {:error, reason}
    end
  end

  defp confirm_and_await(runner_pid, ref, worker, deadline, runner_mon, meta, fun, hook) do
    start_time = System.monotonic_time()
    worker_mon = Process.monitor(worker)

    if System.monotonic_time(:millisecond) >= deadline do
      Process.exit(worker, :kill)
      safe_cast(runner_pid, {:cancel, ref})
      cleanup(ref, worker_mon, runner_mon)
      emit_exception(start_time, meta, :timeout, hook)
      {:error, :timeout}
    else
      TelemetryDispatcher.enqueue(
        [:ab_graph, :layout, :start],
        %{system_time: System.system_time()},
        meta,
        hook
      )

      # The worker runs job code only after this confirmation, so the job payload
      # never passes through the runner's heap.
      send(worker, {:go, ref, fun})
      outcome = await_outcome(ref, worker_mon, runner_mon, runner_pid, deadline)

      if outcome == :deadline do
        Process.exit(worker, :kill)
        safe_cast(runner_pid, {:cancel, ref})
      end

      cleanup(ref, worker_mon, runner_mon)
      report(outcome, start_time, meta, hook)
    end
  end

  defp await_outcome(ref, worker_mon, runner_mon, runner_pid, deadline) do
    remaining = remaining_ms(deadline)

    receive do
      {^ref, {:done, result}} ->
        {:done, result}

      {:DOWN, ^worker_mon, :process, _pid, reason} ->
        # The worker can time out before confirmation or be killed during work.
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            :deadline

          not Process.alive?(runner_pid) ->
            :runner_down

          true ->
            {:crashed, reason}
        end

      {:DOWN, ^runner_mon, :process, _pid, _reason} ->
        receive do
          {^ref, {:done, result}} -> {:done, result}
        after
          0 -> :runner_down
        end
    after
      remaining -> :deadline
    end
  end

  defp build_worker_fun(entry, label, guardian) do
    %{deadline: deadline, heap: heap, caller: caller, ref: ref, meta: meta} = entry
    runner = self()

    fn ->
      Process.set_label({__MODULE__, label, :job, Map.get(meta, :operation, :run)})

      Process.flag(:max_heap_size, %{
        size: heap,
        kill: true,
        error_logger: true,
        include_shared_binaries: true
      })

      Logger.metadata(rung: 22, ab_graph_engine: Map.get(meta, :engine))
      guardian_mon = Process.monitor(guardian)

      receive do
        {:go, ^ref, fun} ->
          if remaining_ms(deadline) > 0 and Process.alive?(guardian) and Process.alive?(caller) and
               Process.alive?(runner) do
            send(ref, {ref, {:done, fun.()}})
          end

        {:DOWN, ^guardian_mon, :process, ^guardian, _reason} ->
          :ok
      after
        remaining_ms(deadline) -> :ok
      end
    end
  end

  defp build_guardian_fun(runner, caller, deadline, label) do
    fn ->
      Process.set_label({__MODULE__, label, :guardian})
      runner_mon = Process.monitor(runner)
      caller_mon = Process.monitor(caller)

      receive do
        {:watch, worker} ->
          worker_mon = Process.monitor(worker)

          receive do
            {:DOWN, ^worker_mon, :process, ^worker, _reason} -> :ok
            {:DOWN, ^runner_mon, :process, ^runner, _reason} -> Process.exit(worker, :kill)
            {:DOWN, ^caller_mon, :process, ^caller, _reason} -> Process.exit(worker, :kill)
          after
            remaining_ms(deadline) -> Process.exit(worker, :kill)
          end

        {:DOWN, ^runner_mon, :process, ^runner, _reason} ->
          :ok

        {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
          :ok
      after
        remaining_ms(deadline) -> :ok
      end
    end
  end

  defp report({:done, {:ok, value}}, start_time, meta, hook) do
    emit_stop(start_time, meta, :ok, hook)
    {:ok, value}
  end

  defp report({:done, {:error, reason}}, start_time, meta, hook) do
    emit_rejected_or_error(start_time, meta, reason, hook)
    {:error, reason}
  end

  defp report({:done, other}, start_time, meta, hook) do
    reason = {:bad_return, other}
    emit_exception(start_time, meta, reason, hook)
    {:error, reason}
  end

  defp report({:crashed, reason}, start_time, meta, hook) do
    emit_exception(start_time, meta, {:crashed, reason}, hook)
    {:error, {:crashed, reason}}
  end

  defp report(:deadline, start_time, meta, hook) do
    emit_exception(start_time, meta, :timeout, hook)
    {:error, :timeout}
  end

  defp report(:runner_down, start_time, meta, hook) do
    emit_exception(start_time, meta, :runner_unavailable, hook)
    {:error, :runner_unavailable}
  end

  defp cleanup(ref, worker_mon, runner_mon) do
    Process.demonitor(worker_mon, [:flush])
    Process.demonitor(runner_mon, [:flush])
    drop_alias(ref)
  end

  # Deactivates the alias so late worker messages are dropped, then clears any
  # message that arrived before deactivation.
  defp drop_alias(ref) do
    Process.unalias(ref)
    flush_alias(ref)
  end

  defp flush_alias(ref) do
    receive do
      {^ref, _msg} -> flush_alias(ref)
    after
      0 -> :ok
    end
  end

  defp safe_call(server, message, timeout) do
    {:ok, GenServer.call(server, message, timeout)}
  rescue
    ArgumentError -> {:error, :runner_unavailable}
    UndefinedFunctionError -> {:error, :runner_unavailable}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :runner_unavailable}
  end

  defp safe_cast(server, message) do
    GenServer.cast(server, message)
  rescue
    ArgumentError -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp remaining_ms(deadline) do
    deadline
    |> Kernel.-(System.monotonic_time(:millisecond))
    |> max(0)
    |> min(@max_timeout)
  end

  defp emit_stop(start_time, meta, status, hook) do
    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    TelemetryDispatcher.enqueue(
      [:ab_graph, :layout, :stop],
      %{duration: duration, duration_ms: duration_ms},
      Map.put(meta, :status, status),
      hook
    )
  end

  defp emit_rejected_or_error(start_time, meta, {:budget_exceeded, _, _, _} = reason, hook) do
    duration = System.monotonic_time() - start_time

    TelemetryDispatcher.enqueue(
      [:ab_graph, :layout, :rejected],
      %{duration: duration},
      Map.put(meta, :reason, reason),
      hook
    )
  end

  defp emit_rejected_or_error(start_time, meta, reason, hook) do
    emit_stop(start_time, Map.put(meta, :reason, reason), :error, hook)
  end

  defp emit_exception(start_time, meta, reason, hook) do
    duration = System.monotonic_time() - start_time

    TelemetryDispatcher.enqueue(
      [:ab_graph, :layout, :exception],
      %{duration: duration},
      Map.put(meta, :reason, reason),
      hook
    )
  end

  ## Runner side

  @impl GenServer
  def init(opts) do
    Process.set_label({__MODULE__, Keyword.get(opts, :label, :default)})
    Process.flag(:message_queue_data, :off_heap)
    # Workers are linked so they die with the runner; trapping keeps a crashing
    # worker from taking the runner down. Permits follow worker monitors.
    Process.flag(:trap_exit, true)

    state = %{
      task_supervisor: Keyword.get(opts, :task_supervisor, AB.Graph.TaskSupervisor),
      starter_supervisor: Keyword.get(opts, :starter_supervisor, AB.Graph.StarterSupervisor),
      max_concurrency: Keyword.get(opts, :max_concurrency, max(System.schedulers_online(), 2)),
      default_timeout: Keyword.get(opts, :default_timeout, @default_timeout),
      default_max_heap_words: Keyword.get(opts, :default_max_heap_words, @default_max_heap_words),
      on_telemetry: Keyword.get(opts, :on_telemetry),
      label: Keyword.get(opts, :label, :default),
      jobs: %{},
      callers: %{},
      guardians: %{},
      refs: %{},
      pending: %{},
      pending_callers: %{}
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    {:reply, %{active: active_count(state), max_concurrency: state.max_concurrency}, state}
  end

  def handle_call({:reserve, request}, {caller_pid, _tag}, state) do
    now = System.monotonic_time(:millisecond)
    deadline = request.started + (request.timeout || state.default_timeout)
    admit_by = request.started + (request.timeout || @admission_timeout)
    active = active_count(state)
    info = %{hook: state.on_telemetry, active: active}

    cond do
      # The caller has already given up waiting: never reserve anything for it.
      now >= min(deadline, admit_by) ->
        {:reply, {:error, :timeout, info}, state}

      active >= state.max_concurrency ->
        {:reply, {:error, :overloaded, info}, state}

      true ->
        guardian_fun = build_guardian_fun(self(), caller_pid, deadline, state.label)

        case StartRequests.enqueue(
               state.starter_supervisor,
               state.max_concurrency,
               {request.ref, :guardian},
               deadline,
               caller_pid,
               guardian_fun
             ) do
          :ok ->
            caller_mon = Process.monitor(caller_pid)

            timer =
              :erlang.start_timer(deadline, self(), {:deadline_pending, request.ref}, abs: true)

            entry = %{
              caller: caller_pid,
              caller_mon: caller_mon,
              timer: timer,
              deadline: deadline,
              ref: request.ref,
              meta: request.meta,
              heap: request.heap || state.default_max_heap_words,
              guardian: nil
            }

            next = %{
              state
              | pending: Map.put(state.pending, request.ref, entry),
                pending_callers: Map.put(state.pending_callers, caller_mon, request.ref)
            }

            grant = %{deadline: deadline, runner_pid: self(), hook: info.hook}
            {:reply, {:ok, grant}, next}

          {:error, reason} ->
            {:reply, {:error, reason, info}, state}
        end
    end
  end

  def handle_call(_unknown, _from, state), do: {:reply, {:error, :unknown_call}, state}

  @impl GenServer
  def handle_cast({:cancel, ref}, state) do
    cond do
      Map.has_key?(state.refs, ref) ->
        {:noreply, kill_job(state, state.refs[ref])}

      Map.has_key?(state.pending, ref) ->
        {:noreply, drop_pending(state, ref)}

      true ->
        {:noreply, state}
    end
  end

  def handle_cast(_unknown, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:child_started, {ref, stage}, {:ok, pid}}, state) do
    case Map.fetch(state.pending, ref) do
      {:ok, entry} ->
        if remaining_ms(entry.deadline) > 0 do
          {:noreply, child_started(stage, pid, entry, state)}
        else
          Process.exit(pid, :kill)
          {:noreply, fail_pending(state, ref, :timeout)}
        end

      :error ->
        Process.exit(pid, :kill)
        {:noreply, state}
    end
  end

  def handle_info({:child_started, {ref, _stage}, {:error, reason}}, state) do
    {:noreply, fail_pending(state, ref, reason)}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.jobs, mon) ->
        {:noreply, release(state, mon)}

      Map.has_key?(state.callers, mon) ->
        {:noreply, kill_job(state, state.callers[mon])}

      Map.has_key?(state.guardians, mon) ->
        {:noreply, kill_job(state, state.guardians[mon])}

      Map.has_key?(state.pending_callers, mon) ->
        {:noreply, drop_pending(state, state.pending_callers[mon])}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, _tref, {:deadline, worker_mon}}, state) do
    {:noreply, kill_job(state, worker_mon)}
  end

  def handle_info({:timeout, _tref, {:deadline_pending, ref}}, state) do
    {:noreply, drop_pending(state, ref)}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    # A live guardian owns cleanup after our exit. Cover the race where its
    # supervisor has stopped it and we have not yet handled its monitor.
    Enum.each(state.jobs, fn {_monitor, job} ->
      unless Process.alive?(job.guardian), do: Process.exit(job.worker, :kill)
    end)
  end

  defp child_started(:guardian, guardian, entry, state) do
    entry = %{entry | guardian: guardian}
    state = put_in(state.pending[entry.ref], entry)
    worker_fun = build_worker_fun(entry, state.label, guardian)

    case StartRequests.enqueue(
           state.task_supervisor,
           state.max_concurrency,
           {entry.ref, :worker},
           entry.deadline,
           guardian,
           worker_fun
         ) do
      :ok -> state
      {:error, reason} -> fail_pending(state, entry.ref, reason)
    end
  end

  defp child_started(:worker, worker, entry, state) do
    guardian = entry.guardian

    if Process.alive?(guardian) do
      :erlang.cancel_timer(entry.timer, async: true, info: false)
      Process.link(worker)
      worker_mon = Process.monitor(worker)
      guardian_mon = Process.monitor(guardian)
      timer = :erlang.start_timer(entry.deadline, self(), {:deadline, worker_mon}, abs: true)

      job = %{
        worker: worker,
        guardian: guardian,
        caller_mon: entry.caller_mon,
        guardian_mon: guardian_mon,
        timer: timer,
        ref: entry.ref
      }

      send(guardian, {:watch, worker})
      send(entry.ref, {entry.ref, {:ready, worker}})

      %{
        state
        | jobs: Map.put(state.jobs, worker_mon, job),
          callers: Map.put(state.callers, entry.caller_mon, worker_mon),
          guardians: Map.put(state.guardians, guardian_mon, worker_mon),
          refs: Map.put(state.refs, entry.ref, worker_mon),
          pending: Map.delete(state.pending, entry.ref),
          pending_callers: Map.delete(state.pending_callers, entry.caller_mon)
      }
    else
      Process.exit(worker, :kill)
      fail_pending(state, entry.ref, :runner_unavailable)
    end
  end

  defp fail_pending(state, ref, reason) do
    send(ref, {ref, {:start_error, reason}})
    drop_pending(state, ref)
  end

  defp active_count(state), do: map_size(state.jobs) + map_size(state.pending)

  defp kill_job(state, worker_mon) do
    case Map.fetch(state.jobs, worker_mon) do
      {:ok, job} ->
        Process.exit(job.worker, :kill)
        state

      :error ->
        state
    end
  end

  defp drop_pending(state, ref) do
    case Map.pop(state.pending, ref) do
      {nil, _pending} ->
        state

      {entry, next_pending} ->
        if entry.guardian, do: Process.exit(entry.guardian, :kill)
        Process.demonitor(entry.caller_mon, [:flush])
        :erlang.cancel_timer(entry.timer, async: true, info: false)

        %{
          state
          | pending: next_pending,
            pending_callers: Map.delete(state.pending_callers, entry.caller_mon)
        }
    end
  end

  # The only place an attached permit is released: the worker is confirmed dead.
  defp release(state, worker_mon) do
    {job, jobs} = Map.pop(state.jobs, worker_mon)
    Process.demonitor(job.caller_mon, [:flush])
    Process.demonitor(job.guardian_mon, [:flush])
    :erlang.cancel_timer(job.timer, async: true, info: false)

    %{
      state
      | jobs: jobs,
        callers: Map.delete(state.callers, job.caller_mon),
        guardians: Map.delete(state.guardians, job.guardian_mon),
        refs: Map.delete(state.refs, job.ref)
    }
  end

  ## Validation helpers

  defp split_opts(opts) do
    if Keyword.keyword?(opts) do
      {runner_opts, rest} = Keyword.split(opts, @runner_opts)
      {:ok, runner_opts, rest}
    else
      {:error, {:invalid_options, opts}}
    end
  end

  defp graph_meta(operation, engine, graph) do
    %{
      operation: operation,
      engine: engine,
      node_count: safe_count(graph.nodes),
      edge_count: safe_count(graph.edges)
    }
  end

  defp safe_count(map) when is_map(map), do: map_size(map)

  defp safe_count(list) when is_list(list) do
    length(list)
  rescue
    ArgumentError -> nil
  end

  defp safe_count(_other), do: nil

  defp safe_layout_name(name) when is_atom(name), do: name
  defp safe_layout_name(_other), do: nil

  defp check_keyword(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:invalid_options, opts}}
  end

  defp check_server(server) do
    if valid_server?(server), do: :ok, else: {:error, {:invalid_option, :runner, server}}
  end

  defp valid_server?(pid) when is_pid(pid), do: true
  defp valid_server?(name) when is_atom(name) and not is_nil(name), do: true
  defp valid_server?({:global, _name}), do: true
  defp valid_server?({:via, mod, name}), do: valid_via?(mod, name)

  defp valid_server?({name, node}) do
    is_atom(name) and not is_nil(name) and is_atom(node) and not is_nil(node)
  end

  defp valid_server?(_other), do: false

  defp valid_name?(nil), do: true
  defp valid_name?(name) when is_atom(name), do: true
  defp valid_name?({:global, _name}), do: true
  defp valid_name?({:via, mod, name}), do: valid_via?(mod, name)
  defp valid_name?(_other), do: false

  defp valid_via?(Registry, {reg, _key}), do: is_atom(reg) and not is_nil(reg)
  defp valid_via?(Registry, _other), do: false
  defp valid_via?(mod, _name), do: is_atom(mod) and not is_nil(mod)

  defp validate_gen_opts(gen_opts) do
    case Keyword.fetch(gen_opts, :name) do
      {:ok, name} ->
        if valid_name?(name), do: :ok, else: {:error, {:invalid_option, :name, name}}

      :error ->
        :ok
    end
  end

  defp validate_start_opts(opts) do
    checks = [
      {:task_supervisor, &valid_server?/1},
      {:starter_supervisor, &valid_server?/1},
      {:max_concurrency, &bounded_pos_int?(&1, @max_concurrency)},
      {:default_timeout, &bounded_pos_int?(&1, @max_timeout)},
      {:default_max_heap_words, &bounded_pos_int?(&1, @max_heap_words)},
      {:on_telemetry, fn hook -> is_nil(hook) or is_function(hook, 3) end}
    ]

    Enum.reduce_while(checks, :ok, fn {key, valid?}, :ok ->
      case Keyword.fetch(opts, key) do
        {:ok, value} ->
          if valid?.(value),
            do: {:cont, :ok},
            else: {:halt, {:error, {:invalid_option, key, value}}}

        :error ->
          {:cont, :ok}
      end
    end)
  end

  defp bounded_pos_int?(value, max_val) do
    is_integer(value) and value > 0 and value <= max_val
  end

  defp validate_opt_bounded_int(_key, nil, _max_val), do: {:ok, nil}

  defp validate_opt_bounded_int(_key, n, max_val)
       when is_integer(n) and n > 0 and n <= max_val do
    {:ok, n}
  end

  defp validate_opt_bounded_int(key, other, _max_val) do
    {:error, {:invalid_option, key, other}}
  end
end
