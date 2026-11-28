defmodule AB.Journal.Reconcile do
  @moduledoc false

  alias AB.Journal
  alias AB.Journal.{Children, EffectIntent, EffectOutcome, Effects, Input, Store}
  alias AB.Observe.{Clock, Label}

  @page_size 128
  @heap_limit 2_000_000

  @spec run(Journal.t(), (EffectIntent.t() -> term()) | nil, Store.timeout_ms()) ::
          {:ok, non_neg_integer()} | {:error, Effects.error()}
  def run(journal, checker, timeout) do
    cond do
      not Input.timeout(timeout) ->
        {:error, {:invalid_input, :timeout}}

      timeout == 0 ->
        {:error, :timeout}

      not is_nil(checker) and not is_function(checker, 1) ->
        {:error, {:invalid_input, :checker}}

      true ->
        reconcile_page(journal, checker, 1, Clock.monotonic_time(Clock.system()) + timeout)
    end
  end

  defp reconcile_page(journal, checker, cursor, deadline) do
    case Journal.list_unresolved(journal, cursor, @page_size, remaining(deadline)) do
      {:ok, []} ->
        Journal.sync(journal, remaining(deadline))

      {:ok, intents} ->
        with {:ok, next} <- reconcile_intents(intents, journal, checker, deadline) do
          reconcile_page(journal, checker, next, deadline)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp reconcile_intents(intents, journal, checker, deadline) do
    Enum.reduce_while(intents, {:ok, nil}, fn {sequence, intent}, _cursor ->
      with {:ok, status} <- check(checker, intent, deadline),
           outcome = %EffectOutcome{intent_id: intent.id, status: status},
           {:ok, _record} <- Journal.record_outcome(journal, outcome, remaining(deadline)) do
        {:cont, {:ok, sequence + 1}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp check(nil, _intent, _deadline), do: {:ok, :ambiguous}

  defp check(checker, intent, deadline) do
    if remaining(deadline) == 0 do
      {:error, :timeout}
    else
      reply = :erlang.alias([:reply])

      try do
        with {:ok, pid} <- start_checker(reply, checker, intent, deadline),
             do: await_checker(pid, reply, deadline)
      after
        :erlang.unalias(reply)
      end
    end
  end

  defp start_checker(reply, checker, intent, deadline) do
    owner = self()

    job = fn ->
      Label.set(:journal_checker, intent.id)
      Logger.metadata(rung: 4)
      Process.flag(:max_heap_size, %{size: @heap_limit, kill: true, error_logger: false})
      owner_monitor = Process.monitor(owner)

      receive do
        {:check, ^reply} ->
          Process.demonitor(owner_monitor, [:flush])
          # The checker must also stop if its caller disappears.
          {:ok, timer} = :timer.kill_after(remaining(deadline), self())

          try do
            send(reply, {reply, outcome(checker, intent)})
          after
            :timer.cancel(timer)
          end

        {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
          :ok
      after
        remaining(deadline) -> :ok
      end
    end

    Children.start(AB.Journal.Checkers, {Task, :start_link, [job]}, deadline)
  end

  defp await_checker(pid, reply, deadline) do
    monitor = Process.monitor(pid)
    send(pid, {:check, reply})

    try do
      receive do
        {^reply, status} ->
          {:ok, status}

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          if remaining(deadline) == 0, do: {:error, :timeout}, else: {:ok, :ambiguous}
      after
        remaining(deadline) ->
          Process.exit(pid, :kill)
          {:error, :timeout}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp outcome(checker, intent) do
    case checker.(intent) do
      status when status in [:succeeded, :failed] -> status
      _unknown -> :ambiguous
    end
  catch
    _kind, _reason -> :ambiguous
  end

  defp remaining(deadline), do: Clock.remaining(Clock.system(), deadline)
end
