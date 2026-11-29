defmodule AB.Agent.Server do
  @moduledoc false
  use GenServer, restart: :transient, shutdown: 5_000

  alias AB.Agent.{Engine, Store}
  alias AB.Observe.Clock

  defstruct [
    :id,
    :root,
    :initial,
    :runtime,
    :store,
    :snapshot,
    :deadline,
    :timer,
    :task,
    seq: 0,
    phase: :boot,
    stop: nil
  ]

  def via(id), do: {:via, Registry, {AB.Agent.Registry, id}}
  def start_link({_, id, _} = args), do: GenServer.start_link(__MODULE__, args, name: via(id))

  @impl true
  def init({root, id, %AB.Agent.Options{initial: initial, runtime: runtime}}) do
    Process.set_label({:ab_agent, id})
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: 1_500_000, kill: true, error_logger: false})
    Logger.metadata(rung: 10, run_id: id)
    {:ok, %__MODULE__{root: root, id: id, initial: initial, runtime: runtime}, {:continue, :work}}
  end

  @impl true
  def handle_continue(:work, state), do: schedule(state)

  @impl true
  def handle_call(:status, _from, state) do
    value =
      if state.snapshot,
        do: Engine.status(state.snapshot),
        else: %{status: :running, turns: 0, target: nil}

    {:reply, {:ok, value}, state}
  end

  def handle_call(:cancel, _from, state) do
    {:reply, :ok, request_stop(state, :cancelled)}
  end

  @impl true
  def handle_info({ref, response}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    worker_result(%{state | task: nil}, response)
  end

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{task: %Task{ref: ref}, phase: :stopping} = state
      ) do
    schedule(%{state | task: nil})
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = state) do
    {:stop, :worker_lost, %{state | task: nil}}
  end

  def handle_info(:deadline, state), do: {:noreply, request_stop(state, :deadline)}
  def handle_info(:work, state), do: schedule(state)
  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}
  def handle_info(_, state), do: {:noreply, state}

  defp request_stop(%{phase: :boot} = state, reason), do: %{state | stop: reason}
  defp request_stop(%{phase: :stopping} = state, _reason), do: state

  defp request_stop(%{phase: :running} = state, reason) do
    if state.task, do: Process.exit(state.task.pid, :kill), else: send(self(), :work)
    %{state | phase: :stopping, stop: reason}
  end

  defp schedule(%{task: %Task{}} = state), do: {:noreply, state}

  defp schedule(state) do
    owner = self()

    task =
      Task.Supervisor.async(AB.Agent.Tasks, fn ->
        Process.set_label({:ab_agent_step, state.id})
        Process.flag(:max_heap_size, %{size: 2_000_000, kill: true, error_logger: false})
        Logger.metadata(rung: 10, run_id: state.id)

        try do
          Store.with_work(state.id, fn ->
            if Process.alive?(owner), do: work(state), else: {:error, :owner_stopped}
          end)
        rescue
          _ -> exit(:agent_step_raised)
        catch
          _, _ -> exit(:agent_step_interrupted)
        end
      end)

    {:noreply, %{state | task: task}}
  end

  defp work(%{phase: :boot} = state) do
    Engine.boot(state.root, state.id, state.initial)
    |> close_finished()
  end

  defp work(%{phase: :running} = state) do
    Engine.step(state.store, state.snapshot, state.seq, state.runtime, state.deadline)
    |> close_finished()
  end

  defp work(%{phase: :stopping} = state) do
    case Engine.stop(state.store, state.stop) do
      {:error, reason} when reason in [:closed, :unavailable] ->
        Engine.boot(state.root, state.id, nil) |> close_finished()

      result ->
        close_finished(result)
    end
  end

  defp close_finished({:ok, store, %{"result" => result}, _} = response)
       when not is_nil(result) do
    _ = Store.close(store)
    response
  end

  defp close_finished(response), do: response

  defp worker_result(state, {:ok, store, snapshot, seq}) do
    state = %{state | store: store, snapshot: snapshot, seq: seq}

    cond do
      snapshot["result"] ->
        finish(state, Engine.status(snapshot))

      state.stop ->
        schedule(%{state | phase: :stopping})

      state.phase == :boot ->
        clock = state.runtime.clock

        remaining =
          min(
            snapshot["limits"]["wall_ms"],
            max(snapshot["expires_at"] - Clock.system_time(clock), 0)
          )

        deadline = Clock.monotonic_time(clock) + remaining
        timer = Clock.send_after(clock, self(), :deadline, remaining)
        schedule(%{state | phase: :running, deadline: deadline, timer: timer})

      true ->
        schedule(state)
    end
  end

  defp worker_result(state, {:error, error}) do
    :telemetry.execute([:ab, :agent, :storage_error], %{count: 1}, %{
      run_id: state.id,
      phase: state.phase,
      reason: classify(error)
    })

    if state.store do
      Task.Supervisor.start_child(AB.Agent.Tasks, fn ->
        Store.exclusive(state.id, fn -> Store.close(state.store) end)
      end)
    end

    result = Engine.result(state.snapshot || %{}, :journal_unavailable)
    finish(state, %{result | reason: error})
  end

  defp classify(reason) when is_atom(reason), do: reason
  defp classify(_), do: :operation_failed

  defp finish(state, result) do
    if state.timer, do: Clock.cancel_timer(state.runtime.clock, state.timer)

    :telemetry.execute([:ab, :agent, :finished], %{turns: result.turns, tokens: result.tokens}, %{
      run_id: state.id,
      status: result.status,
      reason: classify(result.reason)
    })

    if state.runtime.notify, do: send(state.runtime.notify, {:ab_agent_result, state.id, result})
    {:stop, :normal, state}
  end

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: :redacted, message: :redacted, log: []})
end
