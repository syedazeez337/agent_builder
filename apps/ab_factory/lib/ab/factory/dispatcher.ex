defmodule AB.Factory.Dispatcher do
  @moduledoc """
  Persistent, supervised issue-to-merge dispatcher for `AB.Factory`.

  Polls or wakes on ledger changes (`AB.Factory.add/2`, `AB.Factory.decide/3`),
  recovers non-terminal issues automatically on boot, enforces bounded
  concurrency, and supports authoritative operator controls (`pause`, `resume`,
  `cancel`) with `:telemetry` events at every lifecycle boundary.
  """

  use GenServer

  alias AB.Factory.{Config, Issue, Ledger}

  @default_poll_ms 2_000
  @max_heap_words 1_000_000

  @type state :: %{
          root: String.t(),
          ctx: map(),
          poll_ms: pos_integer() | :manual,
          running: %{optional(reference()) => String.t()},
          active_ids: MapSet.t(String.t()),
          paused_ids: MapSet.t(String.t()),
          timer: reference() | nil
        }

  @doc "Starts a supervised dispatcher registered for `root`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    root = Keyword.fetch!(opts, :root)

    with {:ok, normalized} <- Config.normalize(root) do
      GenServer.start_link(__MODULE__, Keyword.put(opts, :root, normalized),
        name: via(normalized)
      )
    end
  end

  @doc "Returns the Registry via-tuple for a factory root."
  @spec via(String.t()) :: {:via, Registry, {AB.Factory.Registry, {:dispatcher, String.t()}}}
  def via(root), do: {:via, Registry, {AB.Factory.Registry, {:dispatcher, root}}}

  @doc "Looks up a running dispatcher pid for `root`, if any."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(root) do
    case Config.normalize(root) do
      {:ok, normalized} ->
        case Registry.lookup(AB.Factory.Registry, {:dispatcher, normalized}) do
          [{pid, _}] -> if Process.alive?(pid), do: pid, else: nil
          [] -> nil
        end

      _ ->
        nil
    end
  end

  @doc "Triggers an immediate dispatch scan on the running dispatcher for `root`."
  @spec dispatch_now(String.t()) :: :ok | {:error, :not_running}
  def dispatch_now(root) do
    case whereis(root) do
      nil -> {:error, :not_running}
      pid -> GenServer.cast(pid, :dispatch_now)
    end
  end

  @doc "Returns live status for the dispatcher managing `root`."
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_running}
  def status(root) do
    case whereis(root) do
      nil -> {:error, :not_running}
      pid -> safe_call(pid, :status)
    end
  end

  @doc "Pauses dispatch for `issue_id`, stopping any active in-flight task without failing its journal."
  @spec pause(String.t(), String.t()) :: :ok | {:error, term()}
  def pause(root, issue_id) when is_binary(issue_id) do
    case whereis(root) do
      nil -> {:error, :not_running}
      pid -> safe_call(pid, {:pause, issue_id})
    end
  end

  @doc "Resumes dispatch for a paused `issue_id`."
  @spec resume(String.t(), String.t()) :: :ok | {:error, term()}
  def resume(root, issue_id) when is_binary(issue_id) do
    case whereis(root) do
      nil -> {:error, :not_running}
      pid -> safe_call(pid, {:resume, issue_id})
    end
  end

  @doc "Cancels an issue on the dispatcher and terminates any active in-flight task."
  @spec cancel(String.t(), String.t()) :: :ok | {:error, term()}
  def cancel(root, issue_id) when is_binary(issue_id) do
    case whereis(root) do
      nil -> {:error, :not_running}
      pid -> safe_call(pid, {:cancel, issue_id})
    end
  end

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    poll_ms = Keyword.get(opts, :poll_ms, @default_poll_ms)
    auto_dispatch = Keyword.get(opts, :auto_dispatch, poll_ms != :manual)

    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    Process.set_label({:factory_dispatcher, root})
    Logger.metadata(rung: 13, factory_root: root)

    case Config.prepare(root, opts) do
      {:ok, ctx} ->
        state = %{
          root: root,
          ctx: ctx,
          poll_ms: poll_ms,
          auto_dispatch: auto_dispatch,
          running: %{},
          active_ids: MapSet.new(),
          paused_ids: MapSet.new(),
          timer: nil
        }

        {:ok, state, {:continue, :recover}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:recover, state) do
    state = if state.auto_dispatch, do: dispatch_eligible(state), else: state
    {:noreply, schedule_poll(state)}
  end

  @impl true
  def handle_cast(:dispatch_now, state) do
    {:noreply, dispatch_eligible(state)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{
      root: state.root,
      repo: state.ctx.repo,
      concurrency: state.ctx.concurrency,
      running: MapSet.to_list(state.active_ids),
      paused: MapSet.to_list(state.paused_ids),
      poll_ms: state.poll_ms
    }

    {:reply, {:ok, reply}, state}
  end

  def handle_call({:pause, issue_id}, _from, state) do
    stop_active_issue(state.root, issue_id)
    state = %{state | paused_ids: MapSet.put(state.paused_ids, issue_id)}

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :paused],
      %{count: 1},
      %{issue_id: issue_id, repo: state.ctx.repo}
    )

    {:reply, :ok, state}
  end

  def handle_call({:resume, issue_id}, _from, state) do
    state =
      %{state | paused_ids: MapSet.delete(state.paused_ids, issue_id)}
      |> dispatch_eligible()

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :resumed],
      %{count: 1},
      %{issue_id: issue_id, repo: state.ctx.repo}
    )

    {:reply, :ok, state}
  end

  def handle_call({:cancel, issue_id}, _from, state) do
    stop_active_issue(state.root, issue_id)
    state = %{state | paused_ids: MapSet.delete(state.paused_ids, issue_id)}

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :cancelled],
      %{count: 1},
      %{issue_id: issue_id, repo: state.ctx.repo}
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:poll, state) do
    state =
      %{state | timer: nil}
      |> dispatch_eligible()
      |> schedule_poll()

    {:noreply, state}
  end

  def handle_info({ref, result}, %{running: running} = state) when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {issue_id, running} = Map.pop(running, ref)
    active_ids = MapSet.delete(state.active_ids, issue_id)

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :completed],
      %{count: 1},
      %{issue_id: issue_id, repo: state.ctx.repo, outcome: elem_outcome(result)}
    )

    next =
      %{state | running: running, active_ids: active_ids}
      |> dispatch_eligible()

    {:noreply, next}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    {issue_id, running} = Map.pop(running, ref)
    active_ids = MapSet.delete(state.active_ids, issue_id)

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :completed],
      %{count: 1},
      %{issue_id: issue_id, repo: state.ctx.repo, outcome: :exit, reason: inspect(reason)}
    )

    next =
      %{state | running: running, active_ids: active_ids}
      |> dispatch_eligible()

    {:noreply, next}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp dispatch_eligible(state) do
    available = max(state.ctx.concurrency - MapSet.size(state.active_ids), 0)

    if available == 0 do
      state
    else
      case AB.Factory.status(state.root) do
        {:ok, issues} ->
          candidates =
            issues
            |> Enum.filter(fn issue ->
              String.downcase(issue.repo) == state.ctx.repo and
                issue.phase not in [:merged, :failed, :held_for_owner] and
                not MapSet.member?(state.active_ids, issue.id) and
                not MapSet.member?(state.paused_ids, issue.id)
            end)
            |> Enum.take(available)

          Enum.reduce(candidates, state, &launch_issue/2)

        {:error, _} ->
          state
      end
    end
  end

  defp launch_issue(issue, state) do
    ctx = state.ctx

    task =
      Task.Supervisor.async_nolink(AB.Factory.DispatchTasks, fn ->
        Issue.run(ctx, issue.id)
      end)

    :telemetry.execute(
      [:ab, :factory, :dispatcher, :dispatched],
      %{count: 1},
      %{issue_id: issue.id, repo: ctx.repo, phase: issue.phase}
    )

    %{
      state
      | running: Map.put(state.running, task.ref, issue.id),
        active_ids: MapSet.put(state.active_ids, issue.id)
    }
  end

  defp stop_active_issue(root, issue_id) do
    case Registry.lookup(AB.Factory.Registry, Ledger.key(root, issue_id)) do
      [{pid, _}] ->
        _ = DynamicSupervisor.terminate_child(AB.Factory.Issues, pid)
        :ok

      [] ->
        :ok
    end
  end

  defp schedule_poll(%{poll_ms: :manual} = state), do: state

  defp schedule_poll(%{poll_ms: ms, timer: nil} = state) when is_integer(ms) and ms > 0 do
    %{state | timer: Process.send_after(self(), :poll, ms)}
  end

  defp schedule_poll(state), do: state

  defp safe_call(pid, msg) do
    GenServer.call(pid, msg, 5_000)
  catch
    :exit, {:timeout, _} -> {:error, :busy}
    :exit, _ -> {:error, :not_running}
  end

  defp elem_outcome({:ok, %{phase: phase}}), do: phase
  defp elem_outcome({:error, _}), do: :error
  defp elem_outcome(_), do: :unknown
end
