defmodule AB.Factory.Issue do
  @moduledoc false
  @behaviour :gen_statem

  alias AB.Factory.{Ledger, Workflow}

  @deadline 2_400_000
  @phase_timeout 5_000

  @spec run(map(), String.t()) :: {:ok, Ledger.projection()} | {:error, term()}
  def run(ctx, id) do
    ref = make_ref()

    case DynamicSupervisor.start_child(AB.Factory.Issues, {__MODULE__, {ctx, id, self(), ref}}) do
      {:ok, pid} ->
        try do
          await(pid, ref)
        after
          DynamicSupervisor.terminate_child(AB.Factory.Issues, pid)
        end

      {:error, :max_children} ->
        {:error, :factory_busy}

      {:error, {:already_started, _}} ->
        {:error, :issue_busy}

      {:error, _} ->
        {:error, :factory_unavailable}
    end
  end

  @spec child_spec(tuple()) :: Supervisor.child_spec()
  def child_spec(args) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      shutdown: 5_000
    }
  end

  @spec start_link(tuple()) :: :gen_statem.start_ret()
  def start_link({ctx, id, _, _} = args) do
    :gen_statem.start_link(
      {:via, Registry, {AB.Factory.Registry, Ledger.key(ctx.root, id)}},
      __MODULE__,
      args,
      []
    )
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({ctx, id, owner, ref}) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: 500_000, kill: true, error_logger: false})
    Process.set_label({:factory_issue, id})
    Logger.metadata(rung: 13, issue_id: id)

    data = %{
      ctx: ctx,
      id: id,
      owner: owner,
      ref: ref,
      monitor: Process.monitor(owner),
      task: nil,
      failures: 0
    }

    {:ok, :recovering, data,
     [{:next_event, :internal, :start}, {{:timeout, :issue}, @deadline, :expired}]}
  end

  @impl true
  def handle_event(:internal, :start, :recovering, data) do
    parent = self()

    task =
      Task.Supervisor.async(AB.Factory.Tasks, fn ->
        Workflow.run(data.ctx, data.id, fn phase ->
          :gen_statem.call(parent, {:phase, phase}, @phase_timeout)
        end)
      end)

    {:keep_state, %{data | task: task}}
  end

  def handle_event({:call, from}, {:phase, phase}, :recovering, data) do
    acknowledge_phase(from, phase, data)
  end

  def handle_event({:call, from}, {:phase, phase}, previous, data) do
    if Ledger.allowed?(previous, phase) do
      acknowledge_phase(from, phase, data)
    else
      {:keep_state_and_data, [{:reply, from, {:error, :invalid_transition}}]}
    end
  end

  def handle_event(:info, {ref, result}, _phase, %{task: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])
    send(data.owner, {data.ref, result})
    {:stop, :normal}
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, pid, _},
        _phase,
        %{monitor: ref, owner: pid} = data
      ),
      do: stop_task(data, :caller_down)

  def handle_event(:info, {:DOWN, ref, :process, _, _}, _phase, %{task: %Task{ref: ref}} = data) do
    if data.failures < 2 do
      :telemetry.execute([:ab, :factory, :recovery], %{count: 1}, %{issue_id: data.id})

      {:next_state, :recovering, %{data | failures: data.failures + 1, task: nil},
       [{:next_event, :internal, :start}]}
    else
      send(data.owner, {data.ref, {:error, :effect_task_unavailable}})
      {:stop, :normal}
    end
  end

  def handle_event({:timeout, :issue}, :expired, _phase, data),
    do: stop_task(data, :issue_timeout)

  def handle_event(:info, _message, _phase, _data), do: :keep_state_and_data

  defp acknowledge_phase(from, phase, data) do
    case from do
      {pid, _} when pid == data.task.pid -> {:next_state, phase, data, [{:reply, from, :ok}]}
      _ -> {:keep_state_and_data, [{:reply, from, {:error, :not_issue_task}}]}
    end
  end

  defp stop_task(data, reason) do
    if data.task, do: Process.exit(data.task.pid, :kill)
    send(data.owner, {data.ref, {:error, reason}})
    {:stop, :normal}
  end

  defp await(pid, ref) do
    monitor = Process.monitor(pid)

    try do
      receive do
        {^ref, result} ->
          result

        {:DOWN, ^monitor, :process, ^pid, _} ->
          {:error, :issue_interrupted}
      after
        @deadline + @phase_timeout -> {:error, :issue_timeout}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end
end
