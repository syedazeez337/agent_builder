defmodule AB.Factory.EffectJournal do
  @moduledoc false

  alias AB.Journal
  alias AB.Journal.Disk
  alias AB.Observe.Fault

  @key {__MODULE__, :checkpoint}

  @spec wrap(Journal.t(), atom()) :: Journal.t()
  def wrap(journal, step), do: %{journal | backend: __MODULE__, handle: {journal.handle, step}}

  @spec record_intent(tuple(), Journal.EffectIntent.t(), timeout()) :: tuple()
  def record_intent({handle, step}, intent, timeout) do
    with {:ok, _} = result <- Disk.record_intent(handle, intent, timeout) do
      Process.put(@key, {intent.id, step, :after_intent})
      result
    end
  end

  @spec record_outcome(tuple(), Journal.EffectOutcome.t(), timeout()) :: tuple()
  def record_outcome({handle, step}, outcome, timeout) do
    with :ok <- after_external(step, outcome),
         {:ok, _} = result <- Disk.record_outcome(handle, outcome, timeout) do
      Process.put(@key, {outcome.intent_id, step, :before_sync})
      result
    end
  end

  @spec sync(tuple(), timeout()) :: tuple()
  def sync({handle, _}, timeout) do
    case Process.delete(@key) do
      {id, step, :after_intent} ->
        with {:ok, _} = result <- Disk.sync(handle, timeout),
             :ok <- checkpoint(:after_intent, step, id),
             do: result

      {id, step, :before_sync} ->
        with :ok <- checkpoint(:before_sync, step, id), do: Disk.sync(handle, timeout)

      nil ->
        Disk.sync(handle, timeout)
    end
  end

  @spec read(tuple(), pos_integer(), pos_integer(), timeout()) :: tuple()
  def read({handle, _}, sequence, limit, timeout), do: Disk.read(handle, sequence, limit, timeout)

  @spec list_unresolved(tuple(), pos_integer(), pos_integer(), timeout()) :: tuple()
  def list_unresolved({handle, _}, sequence, limit, timeout),
    do: Disk.list_unresolved(handle, sequence, limit, timeout)

  @spec list_operator_holds(tuple(), pos_integer(), pos_integer(), timeout()) :: tuple()
  def list_operator_holds({handle, _}, sequence, limit, timeout),
    do: Disk.list_operator_holds(handle, sequence, limit, timeout)

  defp after_external(step, %{status: :succeeded, intent_id: id}),
    do: checkpoint(:after_external, step, id)

  defp after_external(_, _), do: :ok

  defp checkpoint(point, step, id),
    do: Fault.point([:factory, point], %{step: step, intent_id: id})
end
