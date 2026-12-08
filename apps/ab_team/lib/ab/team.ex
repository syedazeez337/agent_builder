defmodule AB.Team do
  @moduledoc """
  Public entry point for the Headless Team Runtime (Milestone 3, Rung 18).

  Coordinates multi-worker plans with disjoint write ownership, an acyclic
  task DAG, bounded objection handling, durable `:gen_statem` checkpointing,
  and typed verdicts usable directly as `AB.Factory.Gate` evidence.
  """

  alias AB.Team.{Plan, Run, Verdict}

  @doc "Starts or resumes a supervised team run under `AB.Team.RunSupervisor`."
  @spec start_run(String.t(), Path.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_run(run_id, root, opts \\ []) when is_binary(run_id) and is_binary(root) do
    child_spec = %{
      id: {Run, run_id},
      start: {Run, :start_link, [Keyword.merge(opts, run_id: run_id, root: root)]},
      restart: :transient
    }

    case DynamicSupervisor.start_child(AB.Team.RunSupervisor, child_spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc "Stops a running team coordinator process."
  @spec stop_run(String.t()) :: :ok | {:error, :not_found}
  def stop_run(run_id) when is_binary(run_id) do
    case GenServer.whereis(Run.via(run_id)) do
      pid when is_pid(pid) -> DynamicSupervisor.terminate_child(AB.Team.RunSupervisor, pid)
      nil -> {:error, :not_found}
    end
  end

  @doc "Builds a validated draft plan with disjoint ownership and acyclic task DAG."
  @spec build_plan(String.t(), map(), [map()], keyword()) :: {:ok, Plan.t()} | {:error, term()}
  defdelegate build_plan(goal, ownership, tasks, opts \\ []), to: Plan, as: :new

  @doc "Returns the current `{phase, data}` snapshot for a run."
  @spec snapshot(String.t() | pid()) :: {:ok, {Run.phase(), map()}} | {:error, term()}
  defdelegate snapshot(run), to: Run

  @doc "Proposes or revises a plan during `:plan`."
  @spec propose_plan(String.t() | pid(), Plan.t()) :: {:ok, Run.phase()} | {:error, term()}
  defdelegate propose_plan(run, plan), to: Run

  @doc "Transitions from `:plan` to `:coordinate`."
  @spec begin_coordinate(String.t() | pid()) :: {:ok, Run.phase()} | {:error, term()}
  defdelegate begin_coordinate(run), to: Run

  @doc "Raises an objection during `:coordinate` or `:acknowledge`."
  @spec raise_objection(String.t() | pid(), map()) ::
          {:ok, {Run.phase(), term()}} | {:error, term()}
  defdelegate raise_objection(run, objection), to: Run

  @doc "Resolves an open objection by ID."
  @spec resolve_objection(String.t() | pid(), String.t(), String.t()) :: :ok | {:error, term()}
  defdelegate resolve_objection(run, objection_id, note), to: Run

  @doc "Freezes the validated plan (`:coordinate` -> `:freeze` -> `:acknowledge`)."
  @spec freeze_plan(String.t() | pid()) :: {:ok, {Run.phase(), Plan.t()}} | {:error, term()}
  defdelegate freeze_plan(run), to: Run

  @doc "Records a worker's acknowledgement of the frozen plan hash."
  @spec acknowledge(String.t() | pid(), String.t(), String.t()) ::
          {:ok, Run.phase()} | {:error, term()}
  defdelegate acknowledge(run, worker_id, plan_hash), to: Run

  @doc "Executes the task DAG in parallel under `AB.Team.WorkerSupervisor`."
  @spec run_work(String.t() | pid(), Run.worker_runner(), keyword()) ::
          {:ok, {Run.phase(), map()}} | {:error, term()}
  defdelegate run_work(run, runner, opts \\ []), to: Run

  @doc "Records commit-bound verification evidence during `:verify`."
  @spec verify(String.t() | pid(), String.t(), term()) :: {:ok, Run.phase()} | {:error, term()}
  defdelegate verify(run, head, receipt), to: Run

  @doc "Records the review decision during `:review`."
  @spec review(String.t() | pid(), :approve | :reject, String.t()) ::
          {:ok, Run.phase()} | {:error, term()}
  defdelegate review(run, decision, summary \\ ""), to: Run

  @doc "Finalizes the typed `AB.Team.Verdict` during `:verdict`."
  @spec finalize_verdict(String.t() | pid()) ::
          {:ok, {Run.phase(), Verdict.t()}} | {:error, term()}
  defdelegate finalize_verdict(run), to: Run

  @doc "Evaluates `AB.Factory.Gate.evaluate/5` using a team verdict as gate evidence."
  @spec evaluate_gate(Verdict.t(), String.t(), String.t() | nil) ::
          {:ok, :ready_to_merge | :held_for_owner} | {:error, term()}
  defdelegate evaluate_gate(verdict, tier, owner_head \\ nil), to: Verdict

  @doc "Builds a disciplined worker brief including test-first and red/green TDD instructions (#128)."
  @spec worker_brief(String.t(), [String.t()], String.t()) :: String.t()
  def worker_brief(task_brief, owned_paths, plan_hash)
      when is_binary(task_brief) and is_list(owned_paths) and is_binary(plan_hash) do
    paths_str = Enum.join(owned_paths, ", ")

    """
    Task (plan #{plan_hash}):
    #{String.trim(task_brief)}

    Write ownership (strictly enforced — do not modify files outside these paths):
    #{paths_str}

    Engineering discipline:
    1. First run the existing tests to establish a clean baseline.
    2. Use red/green TDD: write a failing test first, confirm it fails, then implement the fix.
    3. Use `git bisect` when investigating regressions.
    4. Keep changes minimal, verified, and free of compiler warnings.
    """
  end
end
