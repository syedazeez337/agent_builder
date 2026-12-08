defmodule AB.Team.Run do
  @moduledoc """
  Headless `:gen_statem` lifecycle for a Team Runtime run (Rung 18).

  Phases:
      :plan -> :coordinate -> :freeze -> :acknowledge -> :work -> :verify -> :review -> :verdict

  Terminal states: `:completed`, `:failed`, `:held_for_owner`, `:cancelled`.

  Key guarantees (B1–B17, W1, W2, W8, W9):
  * Exhaustive state transitions — illegal transitions return `{:error, {:invalid_transition, phase, event}}`.
  * Objection loops are strictly bounded by `max_objection_rounds` (default `3`);
    exceeding the bound halts cleanly in `:held_for_owner`.
  * Parallel DAG tasks execute under `AB.Team.WorkerSupervisor` with per-task
    `max_heap_size` and explicit timeouts; every touched path is verified against
    the worker's disjoint write-ownership set.
  * Every transition and task outcome is persisted via `AB.Team.Store` so
    crashing mid-plan or mid-work resumes cleanly without re-running completed tasks.
  """

  @behaviour :gen_statem

  alias AB.Factory.Gate
  alias AB.Team.{DAG, Objection, Ownership, Plan, Store, Verdict}
  alias AB.Workspace.Receipt

  @default_max_objection_rounds 3
  @default_task_timeout_ms 30_000
  @max_worker_heap_words 8_000_000
  @call_timeout_ms 30_000

  @type phase ::
          :plan
          | :coordinate
          | :freeze
          | :acknowledge
          | :work
          | :verify
          | :review
          | :verdict
          | :completed
          | :failed
          | :held_for_owner
          | :cancelled

  @type worker_runner ::
          (DAG.task_spec(), map() ->
             {:ok, %{optional(:touched_paths) => [String.t()], optional(:output) => term()}}
             | {:error, term()})

  @doc "Returns the `Registry` via tuple for `run_id`."
  @spec via(String.t()) :: {:via, Registry, {AB.Team.Registry, String.t()}}
  def via(run_id), do: {:via, Registry, {AB.Team.Registry, run_id}}

  @doc "Starts or resumes a supervised `:gen_statem` team run."
  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) when is_list(opts) do
    run_id = Keyword.fetch!(opts, :run_id)
    :gen_statem.start_link(via(run_id), __MODULE__, opts, [])
  end

  @doc "Returns the current `{phase, snapshot}` of `run_id`."
  @spec snapshot(String.t() | pid(), timeout()) :: {:ok, {phase(), map()}} | {:error, term()}
  def snapshot(run, timeout \\ @call_timeout_ms) do
    call(run, :snapshot, timeout)
  end

  @doc "Submits or revises a plan during `:plan`."
  @spec propose_plan(String.t() | pid(), Plan.t(), timeout()) ::
          {:ok, phase()} | {:error, term()}
  def propose_plan(run, %Plan{} = plan, timeout \\ @call_timeout_ms) do
    call(run, {:propose_plan, plan}, timeout)
  end

  @doc "Advances from `:plan` to `:coordinate`."
  @spec begin_coordinate(String.t() | pid(), timeout()) :: {:ok, phase()} | {:error, term()}
  def begin_coordinate(run, timeout \\ @call_timeout_ms) do
    call(run, :begin_coordinate, timeout)
  end

  @doc "Raises a worker objection during `:coordinate` or `:acknowledge`."
  @spec raise_objection(String.t() | pid(), map() | Objection.t(), timeout()) ::
          {:ok, {phase(), Objection.t()}} | {:error, term()}
  def raise_objection(run, objection, timeout \\ @call_timeout_ms) do
    call(run, {:raise_objection, objection}, timeout)
  end

  @doc "Resolves an open objection by ID."
  @spec resolve_objection(String.t() | pid(), String.t(), String.t(), timeout()) ::
          :ok | {:error, term()}
  def resolve_objection(run, objection_id, note, timeout \\ @call_timeout_ms) do
    call(run, {:resolve_objection, objection_id, note}, timeout)
  end

  @doc "Freezes the validated plan (`:coordinate` -> `:freeze` -> `:acknowledge`)."
  @spec freeze_plan(String.t() | pid(), timeout()) ::
          {:ok, {phase(), Plan.t()}} | {:error, term()}
  def freeze_plan(run, timeout \\ @call_timeout_ms) do
    call(run, :freeze_plan, timeout)
  end

  @doc "Records a worker's acknowledgement of the frozen `plan_hash` during `:acknowledge`."
  @spec acknowledge(String.t() | pid(), String.t(), String.t(), timeout()) ::
          {:ok, phase()} | {:error, term()}
  def acknowledge(run, worker_id, plan_hash, timeout \\ @call_timeout_ms) do
    call(run, {:acknowledge, worker_id, plan_hash}, timeout)
  end

  @doc """
  Executes the task DAG in parallel under `AB.Team.WorkerSupervisor` during `:work`.
  Transitions to `:verify` when all tasks succeed, or `:failed` on unrecoverable error/ownership violation.
  """
  @spec run_work(String.t() | pid(), worker_runner(), keyword()) ::
          {:ok, {phase(), map()}} | {:error, term()}
  def run_work(run, runner, opts \\ []) when is_function(runner, 2) do
    timeout = Keyword.get(opts, :timeout_ms, 60_000)
    call(run, {:run_work, runner, opts}, timeout)
  end

  @doc "Records a commit-bound verification receipt during `:verify` and transitions to `:review`."
  @spec verify(String.t() | pid(), String.t(), Receipt.t(), timeout()) ::
          {:ok, phase()} | {:error, term()}
  def verify(run, head, receipt, timeout \\ @call_timeout_ms) do
    call(run, {:verify, head, receipt}, timeout)
  end

  @doc "Records the cross-family review decision during `:review` and transitions to `:verdict`."
  @spec review(String.t() | pid(), :approve | :reject, String.t(), timeout()) ::
          {:ok, phase()} | {:error, term()}
  def review(run, decision, summary \\ "", timeout \\ @call_timeout_ms) do
    call(run, {:review, decision, summary}, timeout)
  end

  @doc "Emits the final typed `AB.Team.Verdict` during `:verdict` and transitions to terminal state."
  @spec finalize_verdict(String.t() | pid(), timeout()) ::
          {:ok, {phase(), Verdict.t()}} | {:error, term()}
  def finalize_verdict(run, timeout \\ @call_timeout_ms) do
    call(run, :finalize_verdict, timeout)
  end

  @doc "Cancels the run from any non-terminal state."
  @spec cancel(String.t() | pid(), String.t(), timeout()) :: {:ok, phase()} | {:error, term()}
  def cancel(run, reason \\ "cancelled by operator", timeout \\ @call_timeout_ms) do
    call(run, {:cancel, reason}, timeout)
  end

  # --- :gen_statem callbacks ---

  @impl :gen_statem
  def callback_mode, do: :handle_event_function

  @impl :gen_statem
  def init(opts) do
    run_id = Keyword.fetch!(opts, :run_id)
    root = Keyword.fetch!(opts, :root)
    Process.set_label({:ab_team_run, run_id})
    Logger.metadata(rung: 18, team_run_id: run_id)

    max_rounds = Keyword.get(opts, :max_objection_rounds, @default_max_objection_rounds)
    task_timeout = Keyword.get(opts, :task_timeout_ms, @default_task_timeout_ms)
    case_sensitive = Keyword.get(opts, :case_sensitive)

    case Store.load(root, run_id) do
      {:ok, {saved_phase, saved_data}} ->
        {:ok, saved_phase, saved_data}

      {:error, _} ->
        data = %{
          run_id: run_id,
          root: root,
          plan: nil,
          objections: [],
          objection_rounds: 0,
          max_objection_rounds: max_rounds,
          task_timeout_ms: task_timeout,
          case_sensitive: case_sensitive,
          acknowledgements: MapSet.new(),
          task_statuses: %{},
          task_outcomes: %{},
          head: nil,
          receipt: nil,
          review: nil,
          verdict: nil,
          failure_reason: nil
        }

        _ = Store.save(root, run_id, :plan, data)
        {:ok, :plan, data}
    end
  end

  @impl :gen_statem
  def handle_event({:call, from}, :snapshot, phase, data) do
    {:keep_state_and_data, [{:reply, from, {:ok, {phase, data}}}]}
  end

  # Cancel from any non-terminal state
  def handle_event({:call, from}, {:cancel, reason}, phase, data)
      when phase not in [:completed, :failed, :held_for_owner, :cancelled] do
    next_data = %{data | failure_reason: reason}
    persist_and_transition(:cancelled, phase, next_data, from, {:ok, :cancelled})
  end

  # --- :plan ---
  def handle_event({:call, from}, {:propose_plan, %Plan{} = plan}, :plan, data) do
    next_version = if data.plan, do: data.plan.version + 1, else: plan.version
    updated_plan = %{plan | version: next_version, frozen?: false, plan_hash: nil}
    statuses = Map.new(updated_plan.tasks, &{&1.id, :pending})

    next_data = %{
      data
      | plan: updated_plan,
        acknowledgements: MapSet.new(),
        task_statuses: statuses,
        task_outcomes: %{}
    }

    _ = Store.save(data.root, data.run_id, :plan, next_data)
    {:keep_state, next_data, [{:reply, from, {:ok, :plan}}]}
  end

  def handle_event({:call, from}, :begin_coordinate, :plan, %{plan: %Plan{}} = data) do
    if has_open_blockers?(data.objections) do
      {:keep_state_and_data, [{:reply, from, {:error, :open_blockers_remaining}}]}
    else
      persist_and_transition(:coordinate, :plan, data, from, {:ok, :coordinate})
    end
  end

  def handle_event({:call, from}, :begin_coordinate, :plan, %{plan: nil}) do
    {:keep_state_and_data, [{:reply, from, {:error, :no_plan_proposed}}]}
  end

  def handle_event({:call, from}, {:resolve_objection, obj_id, note}, phase, data)
      when phase in [:plan, :coordinate, :acknowledge] do
    {updated, found?} =
      Enum.map_reduce(data.objections, false, fn obj, acc ->
        if obj.id == obj_id do
          {%{obj | status: :resolved, resolution_note: note}, true}
        else
          {obj, acc}
        end
      end)

    if found? do
      next_data = %{data | objections: updated}
      _ = Store.save(data.root, data.run_id, phase, next_data)
      {:keep_state, next_data, [{:reply, from, :ok}]}
    else
      {:keep_state_and_data, [{:reply, from, {:error, :objection_not_found}}]}
    end
  end

  # --- :coordinate and :acknowledge objection handling (bounded!) ---
  def handle_event({:call, from}, {:raise_objection, raw_obj}, phase, data)
      when phase in [:coordinate, :acknowledge] do
    attrs =
      case raw_obj do
        %Objection{} = o -> Map.from_struct(o) |> Map.put(:phase, phase)
        map when is_map(map) -> Map.put(map, :phase, phase)
      end

    case Objection.new(attrs) do
      {:ok, obj} ->
        if not Map.has_key?(data.plan.ownership, obj.worker) do
          {:keep_state_and_data, [{:reply, from, {:error, {:unknown_worker, obj.worker}}}]}
        else
          :telemetry.execute([:ab, :team, :objection], %{count: 1}, %{
            run_id: data.run_id,
            phase: phase,
            severity: obj.severity,
            rung: 18
          })

          next_objections = data.objections ++ [obj]

          if obj.severity == :blocker do
            next_rounds = data.objection_rounds + 1
            next_data = %{data | objections: next_objections, objection_rounds: next_rounds}

            if next_rounds > data.max_objection_rounds do
              held_data = %{next_data | failure_reason: :objection_rounds_exceeded}

              persist_and_transition(
                :held_for_owner,
                phase,
                held_data,
                from,
                {:ok, {:held_for_owner, obj}}
              )
            else
              persist_and_transition(:plan, phase, next_data, from, {:ok, {:plan, obj}})
            end
          else
            next_data = %{data | objections: next_objections}
            _ = Store.save(data.root, data.run_id, phase, next_data)
            {:keep_state, next_data, [{:reply, from, {:ok, {phase, obj}}}]}
          end
        end

      {:error, reason} ->
        {:keep_state_and_data, [{:reply, from, {:error, reason}}]}
    end
  end

  # --- :coordinate -> :freeze -> :acknowledge ---
  def handle_event({:call, from}, :freeze_plan, :coordinate, %{plan: %Plan{} = plan} = data) do
    if has_open_blockers?(data.objections) do
      {:keep_state_and_data, [{:reply, from, {:error, :open_blockers_remaining}}]}
    else
      {:ok, frozen} = Plan.freeze(plan)
      emit_transition(data.run_id, :coordinate, :freeze)
      next_data = %{data | plan: frozen, acknowledgements: MapSet.new()}

      persist_and_transition(
        :acknowledge,
        :freeze,
        next_data,
        from,
        {:ok, {:acknowledge, frozen}}
      )
    end
  end

  # --- :acknowledge -> :work ---
  def handle_event({:call, from}, {:acknowledge, worker_id, plan_hash}, :acknowledge, data) do
    cond do
      not Map.has_key?(data.plan.ownership, worker_id) ->
        {:keep_state_and_data, [{:reply, from, {:error, {:unknown_worker, worker_id}}}]}

      plan_hash != data.plan.plan_hash ->
        {:keep_state_and_data, [{:reply, from, {:error, :stale_plan_hash}}]}

      true ->
        acks = MapSet.put(data.acknowledgements, worker_id)
        next_data = %{data | acknowledgements: acks}
        all_workers = MapSet.new(Plan.workers(data.plan))

        if MapSet.equal?(acks, all_workers) do
          persist_and_transition(:work, :acknowledge, next_data, from, {:ok, :work})
        else
          _ = Store.save(data.root, data.run_id, :acknowledge, next_data)
          {:keep_state, next_data, [{:reply, from, {:ok, :acknowledge}}]}
        end
    end
  end

  # --- :work -> :verify (or :failed) ---
  def handle_event({:call, from}, {:run_work, runner, opts}, :work, data) do
    timeout_ms = Keyword.get(opts, :task_timeout_ms, data.task_timeout_ms)

    ownership_opts =
      if is_nil(data.case_sensitive), do: [], else: [case_sensitive: data.case_sensitive]

    case execute_dag(data, runner, timeout_ms, ownership_opts) do
      {:ok, statuses, outcomes} ->
        next_data = %{data | task_statuses: statuses, task_outcomes: outcomes}
        persist_and_transition(:verify, :work, next_data, from, {:ok, {:verify, outcomes}})

      {:error, reason, statuses, outcomes} ->
        next_data = %{
          data
          | task_statuses: statuses,
            task_outcomes: outcomes,
            failure_reason: reason
        }

        persist_and_transition(:failed, :work, next_data, from, {:error, reason})
    end
  end

  # --- :verify -> :review ---
  def handle_event({:call, from}, {:verify, head, receipt}, :verify, data)
      when is_binary(head) and head != "" do
    case Receipt.validate(receipt, head) do
      :ok ->
        next_data = %{data | head: head, receipt: receipt}
        persist_and_transition(:review, :verify, next_data, from, {:ok, :review})

      {:error, reason} ->
        {:keep_state_and_data, [{:reply, from, {:error, {:invalid_receipt, reason}}}]}
    end
  end

  # --- :review -> :verdict ---
  def handle_event({:call, from}, {:review, decision, summary}, :review, data)
      when decision in [:approve, :reject] do
    next_data = %{data | review: %{decision: decision, summary: summary}}
    persist_and_transition(:verdict, :review, next_data, from, {:ok, :verdict})
  end

  # --- :verdict -> :completed | :failed ---
  def handle_event({:call, from}, :finalize_verdict, :verdict, data) do
    open_blockers = Enum.count(data.objections, &(&1.severity == :blocker and &1.status == :open))

    decision =
      if data.review.decision == :approve and open_blockers == 0 do
        :approve
      else
        :reject
      end

    verdict = %Verdict{
      run_id: data.run_id,
      head: data.head,
      plan_hash: data.plan.plan_hash,
      policy: Gate.version(),
      decision: decision,
      receipt: data.receipt,
      task_outcomes: data.task_outcomes,
      open_blockers: open_blockers,
      summary: data.review.summary
    }

    :telemetry.execute([:ab, :team, :verdict], %{count: 1}, %{
      run_id: data.run_id,
      decision: decision,
      rung: 18
    })

    terminal = if decision == :approve, do: :completed, else: :failed
    next_data = %{data | verdict: verdict}
    persist_and_transition(terminal, :verdict, next_data, from, {:ok, {terminal, verdict}})
  end

  # Catch-all for illegal transitions (B4)
  def handle_event({:call, from}, event, phase, _data) do
    event_name = if is_tuple(event), do: elem(event, 0), else: event
    {:keep_state_and_data, [{:reply, from, {:error, {:invalid_transition, phase, event_name}}}]}
  end

  # --- Parallel DAG execution ---

  defp execute_dag(data, runner, timeout_ms, ownership_opts) do
    do_execute_waves(
      data,
      data.task_statuses,
      data.task_outcomes,
      runner,
      timeout_ms,
      ownership_opts
    )
  end

  defp do_execute_waves(data, statuses, outcomes, runner, timeout_ms, ownership_opts) do
    if Enum.all?(data.plan.tasks, &(Map.get(statuses, &1.id) == :completed)) do
      {:ok, statuses, outcomes}
    else
      ready = DAG.ready_tasks(data.plan.tasks, statuses)

      if ready == [] do
        {:error, :dag_stalled, statuses, outcomes}
      else
        wave_results =
          AB.Team.WorkerSupervisor
          |> Task.Supervisor.async_stream_nolink(
            ready,
            fn task ->
              Process.flag(:max_heap_size, %{
                size: @max_worker_heap_words,
                kill: true,
                error_logger: false
              })

              run_single_task(task, data, runner, ownership_opts)
            end,
            max_concurrency: length(ready),
            timeout: timeout_ms,
            on_timeout: :kill_task,
            ordered: true
          )
          |> Enum.zip(ready)

        {next_statuses, next_outcomes, first_error} =
          Enum.reduce(wave_results, {statuses, outcomes, nil}, fn
            {{:ok, {:ok, outcome}}, task}, {s_acc, o_acc, err} ->
              {Map.put(s_acc, task.id, :completed), Map.put(o_acc, task.id, outcome), err}

            {{:ok, {:error, reason}}, task}, {s_acc, o_acc, err} ->
              {Map.put(s_acc, task.id, :failed), Map.put(o_acc, task.id, %{error: reason}),
               err || {:task_failed, task.id, reason}}

            {{:exit, reason}, task}, {s_acc, o_acc, err} ->
              {Map.put(s_acc, task.id, :failed), Map.put(o_acc, task.id, %{exit: reason}),
               err || {:task_crashed, task.id, reason}}
          end)

        # Checkpoint after every wave so crash recovery skips completed tasks (W1, W2)
        _ =
          Store.save(data.root, data.run_id, :work, %{
            data
            | task_statuses: next_statuses,
              task_outcomes: next_outcomes
          })

        if first_error do
          {:error, first_error, next_statuses, next_outcomes}
        else
          do_execute_waves(data, next_statuses, next_outcomes, runner, timeout_ms, ownership_opts)
        end
      end
    end
  end

  defp run_single_task(task, data, runner, ownership_opts) do
    started = System.monotonic_time()

    result =
      try do
        case runner.(task, %{
               run_id: data.run_id,
               plan_hash: data.plan.plan_hash,
               ownership: Map.fetch!(data.plan.ownership, task.worker)
             }) do
          {:ok, outcome} when is_map(outcome) ->
            touched = Map.get(outcome, :touched_paths, [])

            case Ownership.verify_touched_paths(
                   data.plan.ownership,
                   task.worker,
                   touched,
                   ownership_opts
                 ) do
              :ok -> {:ok, outcome}
              {:error, violation} -> {:error, violation}
            end

          {:error, reason} ->
            {:error, reason}

          other ->
            {:error, {:invalid_worker_result, other}}
        end
      rescue
        e -> {:error, {:worker_exception, Exception.message(e)}}
      end

    :telemetry.execute(
      [:ab, :team, :task],
      %{duration: System.monotonic_time() - started},
      %{
        run_id: data.run_id,
        task_id: task.id,
        worker: task.worker,
        outcome: if(match?({:ok, _}, result), do: :ok, else: :error),
        rung: 18
      }
    )

    result
  end

  defp persist_and_transition(next_phase, prev_phase, next_data, from, reply) do
    _ = Store.save(next_data.root, next_data.run_id, next_phase, next_data)
    emit_transition(next_data.run_id, prev_phase, next_phase)
    {:next_state, next_phase, next_data, [{:reply, from, reply}]}
  end

  defp emit_transition(run_id, from_phase, to_phase) do
    :telemetry.execute([:ab, :team, :transition], %{count: 1}, %{
      run_id: run_id,
      from: from_phase,
      to: to_phase,
      rung: 18
    })
  end

  defp has_open_blockers?(objections) do
    Enum.any?(objections, &(&1.severity == :blocker and &1.status == :open))
  end

  defp call(run_id, req, timeout) when is_binary(run_id) do
    :gen_statem.call(via(run_id), req, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:run_unavailable, reason}}
  end

  defp call(pid, req, timeout) when is_pid(pid) do
    :gen_statem.call(pid, req, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:run_unavailable, reason}}
  end
end
