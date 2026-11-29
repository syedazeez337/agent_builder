defmodule AB.Journal.Disk.Writer do
  @moduledoc false
  @behaviour :gen_statem

  alias AB.Journal.{EffectIntent, EffectOutcome, OperatorHold, Record}
  alias AB.Journal.Disk.Log
  alias AB.Observe.{Clock, Fault, Label}

  @registry AB.Journal.Registry
  @heap_limit 2_000_000
  @max_records 50_000
  @max_bytes 32 * 1024 * 1024
  @idle_check_ms 1_000

  @slot_free 0
  @slot_busy 1
  @slot_closed 2

  @doc false
  @spec start_link(map(), pid(), integer()) :: {:ok, pid()} | {:error, term()}
  def start_link(options, owner, deadline) do
    timeout = min(1_000, Clock.remaining(Clock.system(), deadline))
    name = {:via, Registry, {@registry, options.key}}

    :gen_statem.start_link(
      name,
      __MODULE__,
      {options, owner, deadline},
      timeout: timeout,
      spawn_opt: [
        max_heap_size: %{size: @heap_limit, kill: true, error_logger: false},
        message_queue_data: :off_heap
      ]
    )
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({options, owner, deadline}) do
    Label.set(:journal_writer, options.run.id)
    Logger.metadata(run_id: options.run.id, rung: 4)
    monitor = Process.monitor(owner)
    remaining = Clock.remaining(Clock.system(), deadline)
    data = %{options: options, owner: owner, monitor: monitor, deadline: deadline}
    {:ok, :awaiting_open, data, {:state_timeout, remaining, :open_timeout}}
  end

  @impl true
  def handle_event(
        {:call, {owner, _tag} = from},
        {:open, deadline},
        :awaiting_open,
        %{options: options, owner: owner, monitor: monitor, deadline: deadline}
      ) do
    started = System.monotonic_time()
    table = :ets.new(__MODULE__, [:ordered_set, :private])
    initial = %{table: table, sequence: 0, bytes: 0, pending: 0, blocked: 0}
    result = Log.open(options, initial, &recover/3, deadline)

    :telemetry.execute(
      [:ab, :journal, :disk, :recovery],
      %{duration: System.monotonic_time() - started},
      %{result: elem(result, 0)}
    )

    case result do
      {:ok, run, projection} ->
        if not Process.alive?(owner) do
          {:stop, :normal}
        else
          Process.demonitor(monitor, [:flush])
          slot = :atomics.new(1, signed: false)
          next_data = Map.merge(projection, Map.merge(options, %{run: run, slot: slot}))

          {:next_state, :open, next_data,
           [
             {:reply, from, {:ok, {{self(), slot}, run}}},
             {:state_timeout, @idle_check_ms, :idle_check}
           ]}
        end

      {:error, _reason} = error ->
        Registry.unregister(@registry, options.key)
        {:stop_and_reply, :normal, {:reply, from, error}}
    end
  end

  def handle_event(
        :info,
        {:DOWN, monitor, :process, owner, _reason},
        :awaiting_open,
        %{monitor: monitor, owner: owner}
      ) do
    {:stop, :normal}
  end

  def handle_event(:state_timeout, :open_timeout, :awaiting_open, _data) do
    {:stop, :normal}
  end

  # The writer is the disk I/O worker and the log owner. Admission happens
  # before sending a call, so blocked filesystem work cannot queue requests.
  def handle_event({:call, from}, {operation, deadline}, phase, state)
      when phase in [:open, :busy_suspected] do
    case execute_before_deadline(operation, deadline, state) do
      {:reply, result, next_state} ->
        :atomics.put(next_state.slot, 1, @slot_free)

        {:next_state, :open, next_state,
         [{:reply, from, result}, {:state_timeout, @idle_check_ms, :idle_check}]}

      {:stop, result} ->
        :atomics.put(state.slot, 1, @slot_closed)
        Registry.unregister(@registry, state.key)
        {:stop_and_reply, :normal, {:reply, from, result}}
    end
  end

  # A caller can die between taking the slot and sending the call.
  # Retire an abandoned writer after two consecutive busy idle checks.
  def handle_event(:state_timeout, :idle_check, :open, state) do
    if :atomics.get(state.slot, 1) == @slot_busy do
      {:next_state, :busy_suspected, state, {:state_timeout, @idle_check_ms, :idle_check}}
    else
      {:keep_state_and_data, {:state_timeout, @idle_check_ms, :idle_check}}
    end
  end

  def handle_event(:state_timeout, :idle_check, :busy_suspected, state) do
    if :atomics.get(state.slot, 1) == @slot_busy do
      {:stop, :normal}
    else
      {:next_state, :open, state, {:state_timeout, @idle_check_ms, :idle_check}}
    end
  end

  def handle_event(:info, _msg, _phase, _state) do
    :keep_state_and_data
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{data: :redacted, log: []})
  end

  defp execute_before_deadline(operation, deadline, state) do
    if Clock.remaining(Clock.system(), deadline) == 0 do
      {:reply, {:error, :timeout}, state}
    else
      execute(operation, state)
    end
  end

  defp execute({:page, type, from, limit}, state),
    do: {:reply, {:ok, page(state.table, type, from - 1, limit, [])}, state}

  defp execute({:append, kind, payload}, state) do
    with {:ok, record} <- Record.new(state.run.id, state.sequence + 1, kind, payload),
         :ok <- transition(record, state.table),
         size = :erlang.external_size(record),
         :ok <- capacity(state, size, kind),
         :ok <- fault(state, :append) do
      persist(record, size, state)
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp execute(:sync, state) do
    case fault(state, :before_sync) do
      :ok ->
        case Log.result(
               Fault.run([:journal, :sync_io], %{run_id: state.run.id}, fn ->
                 :disk_log.sync(state.key)
               end)
             ) do
          :ok -> {:reply, {:ok, state.sequence}, state}
          {:error, _reason} = error -> retire(state, error)
        end

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp execute(:close, state), do: {:stop, close(state, :closed)}

  defp execute({:prune, finished_at}, state) do
    result =
      cond do
        state.blocked > 0 ->
          {:reply, {:error, :unresolved_effects}, state}

        finished_at < state.run.created_at_ms ->
          {:reply, {:error, {:invalid_input, :finished_at_ms}}, state}

        state.retention == nil or Clock.system_time(state.clock) < finished_at + state.retention ->
          {:reply, {:error, :retained}, state}

        true ->
          result =
            with {:ok, :closed} <- close(state, :closed),
                 :ok <- fault(state, :prune),
                 :ok <- Log.prune(state.path, state.clock, state.run.id) do
              {:ok, :pruned}
            end

          {:stop, result}
      end

    :telemetry.execute(
      [:ab, :journal, :disk, :prune],
      %{count: 1},
      %{result: elem(elem(result, 1), 0)}
    )

    result
  end

  defp persist(record, size, state) do
    case Log.result(:disk_log.log(state.key, record)) do
      :ok ->
        case fault(state, :after_log) do
          :ok -> {:reply, {:ok, record}, project(record, size, state)}
          {:error, _reason} = error -> retire(state, error)
        end

      {:error, _reason} = error ->
        retire(state, error)
    end
  end

  # If OTP reports an uncertain write, reopen and fold before assigning any
  # more sequences. Retrying with the current projection could reuse one.
  defp retire(state, error) do
    _close_result = :disk_log.close(state.key)
    {:stop, error}
  end

  defp close(state, result) do
    with :ok <- Log.result(:disk_log.close(state.key)), do: {:ok, result}
  end

  defp fault(state, point),
    do: Log.result(Fault.point([:journal, point], %{run_id: state.run.id}))

  defp recover(%Record{sequence: sequence} = record, size, %{sequence: previous} = state)
       when sequence == previous + 1 do
    with :ok <- Record.validate(record),
         :ok <- transition(record, state.table),
         :ok <- capacity(state, size, record.kind) do
      {:ok, project(record, size, state)}
    else
      {:error, reason} when reason in [:unsupported_version, :overloaded] -> {:error, reason}
      {:error, _reason} -> {:error, :corrupt}
    end
  end

  defp recover(_record, _size, _state), do: {:error, :corrupt}

  defp capacity(state, size, kind) do
    pending = pending_after(state, kind)
    max_item = Log.max_item_bytes()

    # Reserve room for unresolved outcomes before accepting more work.
    if state.sequence + 1 + pending <= @max_records and
         size <= max_item and state.bytes + size + pending * max_item <= @max_bytes,
       do: :ok,
       else: {:error, :overloaded}
  end

  defp pending_after(state, "effect_intent"), do: state.pending + 1
  defp pending_after(state, "effect_outcome"), do: state.pending - 1
  defp pending_after(state, _kind), do: state.pending

  defp transition(%Record{kind: "effect_intent", payload: intent}, table) do
    if :ets.member(table, {:intent, intent.id}), do: {:error, :duplicate_intent}, else: :ok
  end

  defp transition(%Record{kind: "effect_outcome", payload: outcome}, table) do
    case :ets.lookup(table, {:intent, outcome.intent_id}) do
      [] -> {:error, :unknown_intent}
      [{_key, :done}] -> {:error, :duplicate_outcome}
      [{_key, _position}] -> :ok
    end
  end

  defp transition(_record, _table), do: :ok

  defp project(record, size, state) do
    :ets.insert(state.table, {{:record, record.sequence}, record})
    delta = effect_projection(record, state.table)

    %{
      state
      | sequence: record.sequence,
        bytes: state.bytes + size,
        pending: pending_after(state, record.kind),
        blocked: state.blocked + delta
    }
  end

  defp effect_projection(%Record{sequence: sequence, payload: %EffectIntent{} = intent}, table) do
    :ets.insert(table, [{{:intent, intent.id}, sequence}, {{:unresolved, sequence}, intent}])
    1
  end

  defp effect_projection(%Record{sequence: sequence, payload: %EffectOutcome{} = outcome}, table) do
    key = {:intent, outcome.intent_id}
    position = :ets.lookup_element(table, key, 2)
    [{{:unresolved, ^position}, intent}] = :ets.take(table, {:unresolved, position})
    :ets.insert(table, {key, :done})

    if outcome.status == :ambiguous do
      :ets.insert(table, {{:hold, sequence}, %OperatorHold{intent: intent, outcome: outcome}})
      0
    else
      -1
    end
  end

  defp effect_projection(_record, _table), do: 0

  defp page(_table, _type, _position, 0, entries), do: Enum.reverse(entries)

  defp page(table, type, position, limit, entries) do
    case :ets.next_lookup(table, {type, position}) do
      {{^type, sequence}, [{_key, value}]} ->
        entry = if type == :record, do: value, else: {sequence, value}
        page(table, type, sequence, limit - 1, [entry | entries])

      _end ->
        Enum.reverse(entries)
    end
  end
end
