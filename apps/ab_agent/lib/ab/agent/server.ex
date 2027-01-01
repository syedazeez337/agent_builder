defmodule AB.Agent.Server do
  @moduledoc false
  @behaviour :gen_statem

  alias AB.Agent.{Engine, Store}
  alias AB.Observe.Clock
  require Logger

  # Bounded per BEAM robustness principles, sized for 200K+ token conversations
  # and request JSON encoding without OOM-killing long multi-turn runs.
  @server_max_heap_words 16_000_000
  @step_max_heap_words 32_000_000

  @type stop_reason :: :cancelled | :deadline
  @type phase ::
          :booting
          | {:booting_stopping, stop_reason()}
          | :running
          | {:stopping_wait_kill, stop_reason()}
          | {:stopping_persist, stop_reason()}

  defstruct [
    :id,
    :root,
    :initial,
    :runtime,
    :store,
    :snapshot,
    :deadline,
    :timer,
    :retry_timer,
    :task,
    seq: 0
  ]

  def child_spec(args) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [args]},
      restart: :transient,
      shutdown: 5_000,
      type: :worker
    }
  end

  def via(id), do: {:via, Registry, {AB.Agent.Registry, id}}

  def start_link({_, id, _} = args) do
    :gen_statem.start_link(via(id), __MODULE__, args, [])
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({root, id, %AB.Agent.Options{initial: initial, runtime: runtime}}) do
    Process.set_label({:ab_agent, id})
    Process.flag(:trap_exit, true)

    Process.flag(:max_heap_size, %{
      size: @server_max_heap_words,
      kill: true,
      error_logger: false
    })

    Logger.metadata(rung: 10, run_id: id)

    data = %__MODULE__{root: root, id: id, initial: initial, runtime: runtime}
    {:ok, :booting, data, {:next_event, :internal, :schedule}}
  end

  @impl true
  def handle_event({:call, from}, :status, _phase, data) do
    value =
      if data.snapshot,
        do: Engine.status(data.snapshot),
        else: %{status: :running, turns: 0, target: nil}

    {:keep_state_and_data, {:reply, from, {:ok, value}}}
  end

  def handle_event({:call, from}, :cancel, phase, data) do
    case transition_stop(phase, data, :cancelled) do
      {:next_state, next_phase, next_data, actions} ->
        {:next_state, next_phase, next_data, [{:reply, from, :ok} | List.wrap(actions)]}

      {:keep_state, next_data} ->
        {:keep_state, next_data, {:reply, from, :ok}}
    end
  end

  def handle_event(:info, :deadline, phase, data) do
    transition_stop(phase, data, :deadline)
  end

  def handle_event(:info, :retry_step, :running, %{task: nil} = data) do
    {:keep_state, %{data | retry_timer: nil}, {:next_event, :internal, :schedule}}
  end

  def handle_event(:info, :retry_step, _phase, data) do
    {:keep_state, %{data | retry_timer: nil}}
  end

  def handle_event(:internal, :schedule, phase, %{task: nil} = data) do
    {:keep_state, %{data | task: spawn_worker(phase, data)}}
  end

  def handle_event(:internal, :schedule, _phase, _data) do
    :keep_state_and_data
  end

  def handle_event(:info, {ref, response}, phase, %{task: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])
    handle_worker_result(phase, %{data | task: nil}, response)
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _, _},
        {:stopping_wait_kill, reason},
        %{task: %Task{ref: ref}} = data
      ) do
    {:next_state, {:stopping_persist, reason}, %{data | task: nil},
     {:next_event, :internal, :schedule}}
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _, _},
        {:stopping_persist, _reason},
        %{task: %Task{ref: ref}} = data
      ) do
    {:keep_state, %{data | task: nil}, {:next_event, :internal, :schedule}}
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _, reason},
        phase,
        %{task: %Task{ref: ref}} = data
      ) do
    classified = classify_worker_exit(reason)
    turns = if is_map(data.snapshot), do: data.snapshot["turns"] || 0, else: 0
    heap_words = process_heap_words(self())

    :telemetry.execute(
      [:ab, :agent, :worker_down],
      %{count: 1, turns: turns, heap_words: heap_words},
      %{run_id: data.id, phase: phase_tag(phase), reason: classified}
    )

    Logger.warning(
      "Agent step worker exited unexpectedly (phase=#{phase_tag(phase)}, turns=#{turns}, reason=#{classified}, heap_words=#{heap_words})"
    )

    {:stop, {:worker_lost, classified}, %{data | task: nil}}
  end

  def handle_event(:info, {:EXIT, _, _}, _phase, _data), do: :keep_state_and_data
  def handle_event(:info, _msg, _phase, _data), do: :keep_state_and_data

  defp transition_stop(:booting, data, reason) do
    {:next_state, {:booting_stopping, reason}, data, []}
  end

  defp transition_stop(:running, %{task: %Task{pid: pid}} = data, reason) do
    data = cancel_retry_timer(data)
    Process.exit(pid, :kill)
    {:next_state, {:stopping_wait_kill, reason}, data, []}
  end

  defp transition_stop(:running, %{task: nil} = data, reason) do
    data = cancel_retry_timer(data)
    {:next_state, {:stopping_persist, reason}, data, {:next_event, :internal, :schedule}}
  end

  defp transition_stop(_already_stopping, data, _reason) do
    {:keep_state, data}
  end

  defp spawn_worker(phase, data) do
    owner = self()
    runtime = Map.put(data.runtime, :agent_owner, owner)
    step_data = %{data | runtime: runtime}

    Task.Supervisor.async(AB.Agent.Tasks, fn ->
      Process.set_label({:ab_agent_step, data.id})

      Process.flag(:max_heap_size, %{
        size: @step_max_heap_words,
        kill: true,
        error_logger: true
      })

      Logger.metadata(rung: 10, run_id: data.id)

      try do
        Store.with_work(data.id, fn ->
          if Process.alive?(owner), do: work(phase, step_data), else: {:error, :owner_stopped}
        end)
      rescue
        exception ->
          Logger.warning("Agent step raised #{inspect(exception.__struct__)}")
          exit({:agent_step_raised, exception.__struct__})
      catch
        kind, _reason ->
          exit({:agent_step_interrupted, kind})
      end
    end)
  end

  defp classify_worker_exit(:killed), do: :killed_or_max_heap
  defp classify_worker_exit({:agent_step_raised, mod}) when is_atom(mod), do: {:raised, mod}
  defp classify_worker_exit(:agent_step_raised), do: :raised

  defp classify_worker_exit({:agent_step_interrupted, kind}) when is_atom(kind),
    do: {:interrupted, kind}

  defp classify_worker_exit(:agent_step_interrupted), do: :interrupted
  defp classify_worker_exit(reason) when is_atom(reason), do: reason
  defp classify_worker_exit(_), do: :worker_lost

  defp process_heap_words(pid) do
    case Process.info(pid, :total_heap_size) do
      {:total_heap_size, words} when is_integer(words) -> words
      _ -> 0
    end
  end

  defp work(phase, data) when phase in [:booting] or elem(phase, 0) == :booting_stopping do
    Engine.boot(data.root, data.id, data.initial)
    |> close_finished()
  end

  defp work(:running, data) do
    Engine.step(data.store, data.snapshot, data.seq, data.runtime, data.deadline)
    |> close_finished()
  end

  defp work({:stopping_persist, reason}, data) do
    case Engine.stop(data.store, reason) do
      {:error, err} when err in [:closed, :unavailable] ->
        Engine.boot(data.root, data.id, nil) |> close_finished()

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

  defp handle_worker_result(phase, data, {:retry_after, delay_ms, store, snapshot, seq}) do
    data = %{data | store: store, snapshot: snapshot, seq: seq} |> cancel_retry_timer()

    cond do
      match?({:booting_stopping, _}, phase) ->
        {:booting_stopping, reason} = phase
        {:next_state, {:stopping_persist, reason}, data, {:next_event, :internal, :schedule}}

      match?({:stopping_wait_kill, _}, phase) ->
        {:stopping_wait_kill, reason} = phase
        {:next_state, {:stopping_persist, reason}, data, {:next_event, :internal, :schedule}}

      true ->
        retry_timer = Clock.send_after(data.runtime.clock, self(), :retry_step, delay_ms)
        {:keep_state, %{data | retry_timer: retry_timer}}
    end
  end

  defp handle_worker_result(phase, data, {:ok, store, snapshot, seq}) do
    data = %{data | store: store, snapshot: snapshot, seq: seq}

    cond do
      snapshot["result"] ->
        finish(data, Engine.status(snapshot))

      match?({:booting_stopping, _}, phase) ->
        {:booting_stopping, reason} = phase
        {:next_state, {:stopping_persist, reason}, data, {:next_event, :internal, :schedule}}

      match?({:stopping_wait_kill, _}, phase) ->
        {:stopping_wait_kill, reason} = phase
        {:next_state, {:stopping_persist, reason}, data, {:next_event, :internal, :schedule}}

      phase == :booting ->
        clock = data.runtime.clock

        remaining =
          min(
            snapshot["limits"]["wall_ms"],
            max(snapshot["expires_at"] - Clock.system_time(clock), 0)
          )

        deadline = Clock.monotonic_time(clock) + remaining
        timer = Clock.send_after(clock, self(), :deadline, remaining)
        next_data = %{data | deadline: deadline, timer: timer}
        {:next_state, :running, next_data, {:next_event, :internal, :schedule}}

      true ->
        {:keep_state, data, {:next_event, :internal, :schedule}}
    end
  end

  defp handle_worker_result(phase, data, {:error, error}) do
    :telemetry.execute([:ab, :agent, :storage_error], %{count: 1}, %{
      run_id: data.id,
      phase: phase_tag(phase),
      reason: classify(error)
    })

    if data.store do
      Task.Supervisor.start_child(AB.Agent.Tasks, fn ->
        Store.exclusive(data.id, fn -> Store.close(data.store) end)
      end)
    end

    result = Engine.result(data.snapshot || %{}, :journal_unavailable)
    finish(data, %{result | reason: error})
  end

  defp phase_tag(:booting), do: :boot
  defp phase_tag({:booting_stopping, _}), do: :boot
  defp phase_tag(:running), do: :running
  defp phase_tag({:stopping_wait_kill, _}), do: :stopping
  defp phase_tag({:stopping_persist, _}), do: :stopping

  defp classify(reason) when is_atom(reason), do: reason
  defp classify(_), do: :operation_failed

  defp cancel_retry_timer(%{retry_timer: nil} = data), do: data

  defp cancel_retry_timer(%{retry_timer: timer} = data) do
    Clock.cancel_timer(data.runtime.clock, timer)
    %{data | retry_timer: nil}
  end

  defp finish(data, result) do
    data = cancel_retry_timer(data)
    if data.timer, do: Clock.cancel_timer(data.runtime.clock, data.timer)

    :telemetry.execute([:ab, :agent, :finished], %{turns: result.turns, tokens: result.tokens}, %{
      run_id: data.id,
      status: result.status,
      reason: classify(result.reason)
    })

    if data.runtime.notify, do: send(data.runtime.notify, {:ab_agent_result, data.id, result})
    {:stop, :normal, data}
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{data: :redacted, state: :redacted, log: []})
  end
end
