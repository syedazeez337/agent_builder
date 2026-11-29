defmodule AB.Journal do
  @moduledoc """
  Backend-independent access to a run journal and its effect records.

  Each run has a single append order shared by ordinary records, intents and
  outcomes. Boot reconciliation examines every recovered intent without an
  outcome before the workflow can advance. A caller-supplied checker rechecks
  the outside world. If the result cannot be established, including when no
  checker is available, the intent goes on operator hold. Reconciliation never
  blindly replays an effect.

  Calls emit `[:ab, :journal, :operation]` with a native-time duration, the
  operation, and its result status. Payloads and error details stay out of events.
  """

  alias AB.Journal.{EffectIntent, EffectOutcome, Effects, Input, Record, Run, Store}

  @enforce_keys [:backend, :handle]
  defstruct [:backend, :handle, :run_id]

  @opaque t :: %__MODULE__{
            backend: module(),
            handle: Store.handle(),
            run_id: AB.Data.ID.t() | nil
          }

  @default_sync_timeout 5_000

  @doc "Returns the run ID bound to this open journal handle."
  @spec run_id(t()) :: AB.Data.ID.t() | nil
  def run_id(%__MODULE__{run_id: run_id}), do: run_id

  @doc """
  Opens a run using a backend that implements both Store and Effects.

  Returns the journal handle and the stored run. When reopening by ID, the
  returned run retains its original creation timestamp.
  """
  @spec open(module(), term(), Run.t(), Store.timeout_ms()) ::
          {:ok, {t(), Run.t()}} | {:error, Store.error()}
  def open(backend, config, run, timeout) do
    case dispatch(backend, :open, [config, run], timeout) do
      {:ok, {handle, stored_run}} ->
        {:ok, {%__MODULE__{backend: backend, handle: handle, run_id: stored_run.id}, stored_run}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Appends a redacted event and returns its assigned journal record."
  @spec append(t(), String.t(), map(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Store.error()}
  def append(journal, kind, payload, timeout),
    do: invoke(journal, :append, [kind, payload], timeout)

  @doc """
  Makes the persistent log durable through the returned sequence, including
  every append acknowledged for the run before the sync request. Sequence 0
  denotes an empty log.
  A failed sync provides no new durability guarantee. The default timeout is
  5,000 milliseconds. Sync the intent before dispatch and sync the observed
  outcome before advancing the workflow.
  """
  @spec sync(t()) :: {:ok, non_neg_integer()} | {:error, Store.error()}
  def sync(journal), do: sync(journal, @default_sync_timeout)

  @doc "Syncs an explicit effect boundary with a caller-supplied timeout in milliseconds."
  @spec sync(t(), Store.timeout_ms()) :: {:ok, non_neg_integer()} | {:error, Store.error()}
  def sync(journal, timeout), do: invoke(journal, :sync, [], timeout)

  @doc "Reads a bounded page of records in ascending sequence order, from an inclusive sequence."
  @spec read(t(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Record.t()]} | {:error, Store.error()}
  def read(journal, from_sequence, limit, timeout),
    do: invoke(journal, :read, [from_sequence, limit], timeout)

  @doc "Closes the run log handle."
  @spec close(t(), Store.timeout_ms()) :: {:ok, :closed} | {:error, Store.error()}
  def close(journal, timeout), do: invoke(journal, :close, [], timeout)

  @doc "Appends an effect intent. Sync before dispatching the effect."
  @spec record_intent(t(), EffectIntent.t(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_intent(journal, intent, timeout),
    do: invoke(journal, :record_intent, [intent], timeout)

  @doc "Appends an observed outcome. An ambiguous outcome places the effect on operator hold."
  @spec record_outcome(t(), EffectOutcome.t(), Store.timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_outcome(journal, outcome, timeout),
    do: invoke(journal, :record_outcome, [outcome], timeout)

  @doc """
  Lists intents without an outcome from an inclusive intent sequence.

  During boot reconciliation, pass each recovered intent to the caller's
  checker. If the outside state cannot be established, record and sync an
  ambiguous outcome to hold the effect for an operator. Never dispatch the
  effect as part of this check.
  """
  @spec list_unresolved(t(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Effects.unresolved_entry()]} | {:error, Effects.error()}
  def list_unresolved(journal, from_sequence, limit, timeout),
    do: invoke(journal, :list_unresolved, [from_sequence, limit], timeout)

  @doc "Lists held effects from an inclusive ambiguous outcome sequence."
  @spec list_operator_holds(t(), Store.sequence(), Store.limit(), Store.timeout_ms()) ::
          {:ok, [Effects.hold_entry()]} | {:error, Effects.error()}
  def list_operator_holds(journal, from_sequence, limit, timeout),
    do: invoke(journal, :list_operator_holds, [from_sequence, limit], timeout)

  @doc """
  Checks unresolved intents and syncs the resulting outcomes. Call after
  reopening and before starting other work for the run. The checker receives
  one intent and answers `:succeeded`, `:failed` or `:unknown`. An unknown
  result, checker error or missing checker produces an operator hold.

  The timeout covers the whole operation. After a timeout or storage error,
  reopen or retry reconciliation before advancing the workflow. A successful
  call returns the synced sequence. The checker must only inspect external state.
  """
  @spec reconcile(
          t(),
          (EffectIntent.t() -> :succeeded | :failed | :unknown) | nil,
          Store.timeout_ms()
        ) :: {:ok, non_neg_integer()} | {:error, Effects.error()}
  def reconcile(journal, checker, timeout) do
    measure(:reconcile, fn -> AB.Journal.Reconcile.run(journal, checker, timeout) end)
  end

  defp invoke(%__MODULE__{backend: backend, handle: handle}, operation, args, timeout),
    do: dispatch(backend, operation, [handle | args], timeout)

  defp invoke(_journal, _operation, _args, _timeout), do: {:error, {:invalid_input, :handle}}

  defp dispatch(backend, operation, args, timeout) do
    measure(operation, fn ->
      cond do
        not Input.timeout(timeout) -> {:error, {:invalid_input, :timeout}}
        timeout == 0 -> {:error, :timeout}
        true -> apply(backend, operation, args ++ [timeout])
      end
    end)
  end

  defp measure(operation, call) do
    started = System.monotonic_time()
    result = call.()

    :telemetry.execute(
      [:ab, :journal, :operation],
      %{duration: System.monotonic_time() - started},
      %{operation: operation, result: elem(result, 0)}
    )

    result
  end
end
