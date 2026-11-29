defmodule AB.Tools.Testing.MemoryJournal do
  @moduledoc """
  In-memory `AB.Journal.Store` and `AB.Journal.Effects` backend for tests and
  downstream rungs building against `ab_tools` mocks.

  Start under a test supervisor with `start_link/1`, then open a run via
  `AB.Journal.open(AB.Tools.Testing.MemoryJournal, server, run, 5_000)` or use
  the `open_run/2` convenience helper.
  """

  use GenServer

  @behaviour AB.Journal.Store
  @behaviour AB.Journal.Effects

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome, Effects, OperatorHold, Record, Run, Store}
  alias AB.Observe.Label

  @capacity 1_024
  @call_timeout 5_000

  @doc "Starts an in-memory journal writer process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, _opts} = Keyword.pop(opts, :name)

    gen_opts =
      [spawn_opt: [max_heap_size: %{size: 2_000_000, kill: true, error_logger: false}]] ++
        if(name, do: [name: name], else: [])

    GenServer.start_link(__MODULE__, :ok, gen_opts)
  end

  @doc """
  Convenience helper that opens a new run on `server` and returns
  `{:ok, {journal, run}}`.
  """
  @spec open_run(GenServer.server(), keyword()) ::
          {:ok, {Journal.t(), Run.t()}} | {:error, Store.error()}
  def open_run(server, opts \\ []) when is_list(opts) do
    run_id = Keyword.get_lazy(opts, :run_id, fn -> ID.new!("run") end)
    created_at_ms = Keyword.get(opts, :created_at_ms, System.system_time(:millisecond))
    timeout = Keyword.get(opts, :timeout, @call_timeout)
    run = %Run{id: run_id, created_at_ms: created_at_ms}
    Journal.open(__MODULE__, server, run, timeout)
  end

  @doc "Returns all stored records in ascending sequence order for test assertions."
  @spec records(GenServer.server()) :: [Record.t()]
  def records(server) do
    GenServer.call(server, :all_records, @call_timeout)
  end

  @impl Store
  def open(server, run, timeout) do
    call(server, {:open, run}, timeout)
  end

  @impl Store
  def append(handle, kind, payload, timeout) do
    if kind in ["effect_intent", "effect_outcome"] do
      {:error, {:invalid_input, :kind}}
    else
      request(handle, {:append, kind, payload}, timeout)
    end
  end

  @impl Store
  def sync(handle, timeout), do: request(handle, :sync, timeout)

  @impl Store
  def read(handle, sequence, limit, timeout),
    do: request(handle, {:read, sequence, limit}, timeout)

  @impl Store
  def close(handle, timeout), do: request(handle, :close, timeout)

  @impl Effects
  def record_intent(handle, intent, timeout),
    do: request(handle, {:effect, "effect_intent", intent}, timeout)

  @impl Effects
  def record_outcome(handle, outcome, timeout),
    do: request(handle, {:effect, "effect_outcome", outcome}, timeout)

  @impl Effects
  def list_unresolved(handle, sequence, limit, timeout),
    do: request(handle, {:unresolved, sequence, limit}, timeout)

  @impl Effects
  def list_operator_holds(handle, sequence, limit, timeout),
    do: request(handle, {:holds, sequence, limit}, timeout)

  @impl GenServer
  def init(:ok) do
    Label.set(:tools_memory_journal)
    {:ok, %{run: nil, token: nil, records: [], sequence: 0}}
  end

  @impl GenServer
  def handle_call(:all_records, _from, state) do
    {:reply, Enum.reverse(state.records), state}
  end

  def handle_call({:open, run}, _from, state) do
    with :ok <- Run.validate(run),
         :ok <- can_open(state, run) do
      token = make_ref()
      stored_run = state.run || run
      {:reply, {:ok, {{self(), token}, stored_run}}, %{state | run: stored_run, token: token}}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({token, operation}, _from, %{token: token} = state) do
    execute(operation, state)
  end

  def handle_call({_token, _operation}, _from, state) do
    {:reply, {:error, :closed}, state}
  end

  defp can_open(%{run: %Run{id: stored_id}}, %Run{id: requested_id})
       when stored_id != requested_id,
       do: {:error, :run_conflict}

  defp can_open(%{token: nil}, _run), do: :ok
  defp can_open(_state, _run), do: {:error, :already_open}

  defp request({pid, token}, operation, timeout) when is_pid(pid) and is_reference(token) do
    call(pid, {token, operation}, timeout)
  end

  defp request(_handle, _operation, _timeout), do: {:error, {:invalid_input, :handle}}

  defp call(server, message, timeout) do
    if timeout == 0 do
      {:error, :timeout}
    else
      GenServer.call(server, message, timeout)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, :unavailable}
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

      _record, acc ->
        acc
    end)
  end
end
