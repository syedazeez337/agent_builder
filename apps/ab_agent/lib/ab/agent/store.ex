defmodule AB.Agent.Store do
  @moduledoc false

  alias AB.Agent.Registry, as: RunRegistry
  alias AB.Data.BlobStore
  alias AB.Journal
  alias AB.Journal.{Disk, EffectIntent, EffectOutcome, Run}

  @timeout 5_000
  @snapshot_bytes 2 * 1024 * 1024

  def open(root, id, create?), do: AB.Agent.Lease.open(root, id, create?)

  def open_disk(root, id, create?) do
    logs = Path.join(root, "runs")
    log = Path.join(logs, id <> ".log")

    with :ok <- present(log, create?),
         :ok <- File.mkdir_p(logs),
         {:ok, blobs} <-
           BlobStore.open_disk(Path.join(root, "blobs"), max_blob_bytes: @snapshot_bytes),
         run = %Run{id: id, created_at_ms: System.system_time(:millisecond)},
         {:ok, {journal, run}} <- Journal.open(Disk, [root: logs], run, @timeout) do
      {:ok, %{journal: journal, run: run, blobs: blobs, log_path: log}}
    end
  end

  defp present(_, true), do: :ok

  defp present(log, false) do
    case File.lstat(log) do
      {:ok, %{type: :regular}} -> :ok
      {:error, :enoent} -> {:error, :run_not_found}
      _ -> {:error, :journal_unavailable}
    end
  end

  def close(store), do: AB.Agent.Lease.close(store)

  def close_after_failed_boot(store, discard_empty?) do
    empty? =
      discard_empty? and
        match?(
          {:ok, []},
          retry_busy(fn timeout -> Journal.read(store.journal, 1, 1, timeout) end)
        )

    if match?({:ok, :closed}, close(store)) and empty? do
      File.rm(store.log_path)
    end
  end

  def close_disk(store), do: retry_busy(fn timeout -> Journal.close(store.journal, timeout) end)
  def sync(store), do: retry_busy(fn timeout -> Journal.sync(store.journal, timeout) end)

  def checkpoint(store, snapshot) do
    with {:ok, digest} <- put_snapshot(store, snapshot) do
      append(store, "agent_checkpoint", %{"snapshot" => digest})
    end
  end

  def intent(store, operation) do
    intent = %EffectIntent{id: AB.Data.ID.new!(), operation: operation, arguments: %{}}

    with {:ok, record} <- Journal.record_intent(store.journal, intent, @timeout),
         {:ok, _} <- Journal.sync(store.journal, @timeout) do
      {:ok, intent, record.sequence}
    end
  end

  def outcome(store, intent, status, snapshot, target \\ nil, extra_details \\ %{}) do
    with {:ok, details} <- outcome_details(store, snapshot),
         details = if(target, do: Map.put(details, "target", target), else: details),
         details =
           if(map_size(extra_details) > 0, do: Map.merge(details, extra_details), else: details),
         outcome = %EffectOutcome{intent_id: intent.id, status: status, details: details},
         {:ok, record} <- Journal.record_outcome(store.journal, outcome, @timeout),
         {:ok, _} <- Journal.sync(store.journal, @timeout) do
      {:ok, record.sequence}
    end
  end

  defp outcome_details(_, nil), do: {:ok, %{}}

  defp outcome_details(store, snapshot) do
    with {:ok, digest} <- put_snapshot(store, snapshot), do: {:ok, %{"snapshot" => digest}}
  end

  defp put_snapshot(store, snapshot) do
    with {:ok, %{digest: digest}} <- BlobStore.put_json(store.blobs, snapshot), do: {:ok, digest}
  end

  defp append(store, kind, payload) do
    with {:ok, record} <- Journal.append(store.journal, kind, payload, @timeout),
         {:ok, _} <- Journal.sync(store.journal, @timeout) do
      {:ok, record.sequence}
    end
  end

  def projection(store, from \\ 1) do
    scan(store.journal, from, %{seq: from - 1, digest: nil, intent: nil, outcome: nil})
  end

  def snapshot(_store, %{digest: nil}), do: {:ok, nil}

  def snapshot(store, %{digest: digest}) do
    with {:ok, bytes} <- BlobStore.get(store.blobs, digest, max_bytes: @snapshot_bytes),
         {:ok, %{"version" => 1} = snapshot} <- JSON.decode(bytes) do
      {:ok, snapshot}
    else
      _ -> {:error, :invalid_checkpoint}
    end
  end

  def hold_pending(store) do
    with :ok <- wait_for({:file_effect, store.run.id}),
         {:ok, _} <- Journal.reconcile(store.journal, nil, @timeout) do
      :ok
    end
  end

  def exclusive(id, fn_work) do
    key = {:work, id}

    case Registry.register(RunRegistry, key, nil) do
      {:ok, _} ->
        try do
          fn_work.()
        after
          Registry.unregister(RunRegistry, key)
        end

      {:error, {:already_registered, _}} ->
        {:error, :work_lock_busy}
    end
  end

  def with_work(id, fun, deadline \\ System.monotonic_time(:millisecond) + @timeout) do
    case exclusive(id, fun) do
      {:error, :work_lock_busy} = error ->
        if System.monotonic_time(:millisecond) < deadline do
          AB.Observe.Clock.sleep(AB.Observe.Clock.system(), 10)
          with_work(id, fun, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  def wait_for(key) do
    case Registry.lookup(RunRegistry, key) do
      [] ->
        :ok

      [{pid, _}] ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          @timeout ->
            Process.demonitor(ref, [:flush])
            {:error, :busy}
        end
    end
  end

  defp scan(journal, from, projection) do
    case retry_busy(fn timeout -> Journal.read(journal, from, 128, timeout) end) do
      {:ok, []} ->
        {:ok, projection}

      {:ok, records} ->
        updated = Enum.reduce(records, projection, &fold/2)
        scan(journal, updated.seq + 1, updated)

      {:error, _} = error ->
        error
    end
  end

  defp retry_busy(operation, deadline \\ System.monotonic_time(:millisecond) + @timeout) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case operation.(remaining) do
      {:error, :overloaded} when remaining > 10 ->
        AB.Observe.Clock.sleep(AB.Observe.Clock.system(), 10)
        retry_busy(operation, deadline)

      result ->
        result
    end
  end

  defp fold(record, projection) do
    next = %{projection | seq: record.sequence}

    case record do
      %{kind: "agent_checkpoint", payload: %{"snapshot" => digest}} ->
        %{next | digest: digest, intent: nil, outcome: nil}

      %{kind: "effect_intent", payload: intent} ->
        %{next | intent: intent, outcome: nil}

      %{kind: "effect_outcome", payload: %EffectOutcome{details: %{"snapshot" => digest}}} ->
        %{next | digest: digest, intent: nil, outcome: nil}

      %{kind: "effect_outcome", payload: %EffectOutcome{intent_id: id} = outcome}
      when next.intent.id == id ->
        %{next | outcome: outcome}

      _ ->
        next
    end
  end
end
