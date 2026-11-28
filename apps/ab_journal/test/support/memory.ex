defmodule AB.Journal.Memory do
  @moduledoc """
  Test-only, non-durable implementation of Store and Effects. Start one writer
  per run under a test supervisor. Pass its `{registry, key}` as the backend
  configuration to `AB.Journal.open/4`.

  Sync returns a sequence for testing effect boundaries. Closing and reopening
  the live writer preserves records. Stopping the writer loses its state.
  """

  use GenServer

  @behaviour AB.Journal.Store
  @behaviour AB.Journal.Effects

  alias AB.Journal.{EffectIntent, EffectOutcome, Effects, Input, OperatorHold, Record, Run, Store}

  @capacity 1_024
  @typep handle :: {pid(), reference()}

  @doc "Starts a test writer under the caller's supervisor, registered by key."
  @spec start_link({module(), term()}) :: GenServer.on_start()
  def start_link({registry, key}) do
    GenServer.start_link(__MODULE__, key,
      name: {:via, Registry, {registry, key}},
      timeout: 5_000,
      spawn_opt: [max_heap_size: %{size: 2_000_000, kill: true, error_logger: false}]
    )
  end

  @impl Store
  @spec open({module(), term()}, Run.t(), Store.timeout_ms()) ::
          {:ok, {handle(), Run.t()}} | {:error, Store.error()}
  def open({registry, key}, run, timeout) when is_atom(registry),
    do: call({:via, Registry, {registry, key}}, {:open, run}, timeout)

  def open(_config, _run, _timeout), do: {:error, {:invalid_input, :config}}

  @impl Store
  @spec append(handle(), String.t(), map(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Store.error()}
  def append(handle, kind, payload, timeout) do
    if kind in ["effect_intent", "effect_outcome"] do
      {:error, {:invalid_input, :kind}}
    else
      request(handle, {:append, kind, payload}, timeout)
    end
  end

  @impl Store
  @spec sync(handle(), Store.timeout_ms()) :: {:ok, non_neg_integer()} | {:error, Store.error()}
  def sync(handle, timeout), do: request(handle, :sync, timeout)

  @impl Store
  @spec read(handle(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Record.t()]} | {:error, Store.error()}
  def read(handle, sequence, limit, timeout), do: page(handle, :read, sequence, limit, timeout)

  @impl Store
  @spec close(handle(), Store.timeout_ms()) :: {:ok, :closed} | {:error, Store.error()}
  def close(handle, timeout), do: request(handle, :close, timeout)

  @impl Effects
  @spec record_intent(handle(), EffectIntent.t(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_intent(handle, intent, timeout),
    do: request(handle, {:effect, "effect_intent", intent}, timeout)

  @impl Effects
  @spec record_outcome(handle(), EffectOutcome.t(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_outcome(handle, outcome, timeout),
    do: request(handle, {:effect, "effect_outcome", outcome}, timeout)

  @impl Effects
  @spec list_unresolved(handle(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Effects.unresolved_entry()]} | {:error, Effects.error()}
  def list_unresolved(handle, sequence, limit, timeout),
    do: page(handle, :unresolved, sequence, limit, timeout)

  @impl Effects
  @spec list_operator_holds(handle(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Effects.hold_entry()]} | {:error, Effects.error()}
  def list_operator_holds(handle, sequence, limit, timeout),
    do: page(handle, :holds, sequence, limit, timeout)

  @impl GenServer
  def init(_key) do
    Process.set_label({AB.Journal.Memory, :writer})
    {:ok, %{run: nil, token: nil, records: [], sequence: 0}}
  end

  @impl GenServer
  def handle_call({:open, run}, _from, state) do
    with :ok <- Run.validate(run),
         :ok <- can_open(state, run) do
      token = make_ref()
      stored_run = state.run || run
      Logger.metadata(run_id: stored_run.id, rung: 4)
      {:reply, {:ok, {{self(), token}, stored_run}}, %{state | run: stored_run, token: token}}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({token, operation}, _from, %{token: token} = state),
    do: execute(operation, state)

  def handle_call({_token, _operation}, _from, state), do: {:reply, {:error, :closed}, state}

  defp can_open(%{run: %Run{id: stored_id}}, %Run{id: requested_id})
       when stored_id != requested_id,
       do: {:error, :run_conflict}

  defp can_open(%{token: nil}, _run), do: :ok
  defp can_open(_state, _run), do: {:error, :already_open}

  defp page(handle, operation, sequence, limit, timeout) do
    cond do
      not Input.sequence(sequence) -> {:error, {:invalid_input, :sequence}}
      not Input.limit(limit) -> {:error, {:invalid_input, :limit}}
      true -> request(handle, {operation, sequence, limit}, timeout)
    end
  end

  defp request({pid, token}, operation, timeout) when is_pid(pid) and is_reference(token),
    do: call(pid, {token, operation}, timeout)

  defp request(_handle, _operation, _timeout), do: {:error, {:invalid_input, :handle}}

  defp call(server, message, timeout) do
    cond do
      not Input.timeout(timeout) -> {:error, {:invalid_input, :timeout}}
      timeout == 0 -> {:error, :timeout}
      true -> GenServer.call(server, message, timeout)
    end
  catch
    :exit, {:timeout, {GenServer, :call, _args}} -> {:error, :timeout}
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :unavailable}
  end

  defp execute(:sync, state), do: {:reply, {:ok, state.sequence}, state}
  defp execute(:close, state), do: {:reply, {:ok, :closed}, %{state | token: nil}}

  defp execute({:read, sequence, limit}, state) do
    records = state.records |> Enum.reverse() |> Enum.drop(sequence - 1) |> Enum.take(limit)
    {:reply, {:ok, records}, state}
  end

  defp execute({:unresolved, sequence, limit}, state) do
    {intents, outcomes} = effects(state.records)

    unresolved =
      for {id, {position, intent}} <- intents,
          position >= sequence,
          not Map.has_key?(outcomes, id),
          do: {position, intent}

    {:reply, {:ok, unresolved |> Enum.sort_by(&elem(&1, 0)) |> Enum.take(limit)}, state}
  end

  defp execute({:holds, sequence, limit}, state) do
    {intents, outcomes} = effects(state.records)

    holds =
      for {id, {position, %EffectOutcome{status: :ambiguous} = outcome}} <- outcomes,
          position >= sequence do
        {_position, intent} = Map.fetch!(intents, id)
        {position, %OperatorHold{intent: intent, outcome: outcome}}
      end

    {:reply, {:ok, holds |> Enum.sort_by(&elem(&1, 0)) |> Enum.take(limit)}, state}
  end

  defp execute({:append, kind, payload}, state) do
    append_result(Record.new(state.run.id, state.sequence + 1, kind, payload), state)
  end

  defp execute({:effect, kind, payload}, state) do
    result =
      with {:ok, record} <- Record.new(state.run.id, state.sequence + 1, kind, payload),
           :ok <- effect_transition(payload, effects(state.records)) do
        {:ok, record}
      end

    append_result(result, state)
  end

  defp append_result({:ok, _record}, %{sequence: @capacity} = state),
    do: {:reply, {:error, :overloaded}, state}

  defp append_result({:ok, record}, state) do
    state = %{state | sequence: record.sequence, records: [record | state.records]}
    {:reply, {:ok, record}, state}
  end

  defp append_result({:error, _reason} = error, state), do: {:reply, error, state}

  defp effect_transition(%EffectIntent{id: id}, {intents, _outcomes}) do
    if Map.has_key?(intents, id), do: {:error, :duplicate_intent}, else: :ok
  end

  defp effect_transition(%EffectOutcome{intent_id: id}, {intents, outcomes}) do
    cond do
      not Map.has_key?(intents, id) -> {:error, :unknown_intent}
      Map.has_key?(outcomes, id) -> {:error, :duplicate_outcome}
      true -> :ok
    end
  end

  defp effects(records) do
    Enum.reduce(records, {%{}, %{}}, fn
      %Record{sequence: sequence, payload: %EffectIntent{id: id} = intent}, {intents, outcomes} ->
        {Map.put(intents, id, {sequence, intent}), outcomes}

      %Record{sequence: sequence, payload: %EffectOutcome{intent_id: id} = outcome},
      {intents, outcomes} ->
        {intents, Map.put(outcomes, id, {sequence, outcome})}

      _record, effects ->
        effects
    end)
  end
end
