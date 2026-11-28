defmodule AB.Journal.DiskTest do
  use AB.Journal.StoreCase, async: true
  use ExUnitProperties

  alias AB.Journal.{Disk, Run}
  alias AB.Observe.{Clock, Fault}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    clock = Clock.Test.clock(start_supervised!(Clock.Test))
    run = %Run{id: ID.new!("run"), created_at_ms: Clock.system_time(clock)}
    root = Path.join(tmp_dir, Base.encode16(:crypto.strong_rand_bytes(4), case: :lower))
    config = [root: root, clock: clock, retention_ms: 100]
    assert {:ok, {journal, ^run}} = Journal.open(Disk, config, run, @journal_timeout)
    on_exit(fn -> stop_writer(run) end)

    %{
      backend: Disk,
      config: config,
      journal: journal,
      run: run,
      clock: clock,
      path: Path.join(root, run.id <> ".log")
    }
  end

  property "recovers a valid prefix at any torn frame boundary", ctx do
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    prefix_size = File.stat!(ctx.path).size

    assert {:ok, _} =
             Journal.append(ctx.journal, "step", %{"value" => "résumé"}, @journal_timeout)

    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    full = File.read!(ctx.path)

    check all(tail <- integer(1..(byte_size(full) - prefix_size - 1)), max_runs: 32) do
      root = Path.join(ctx.config[:root], "ré-" <> Base.encode16(:crypto.strong_rand_bytes(4)))
      File.mkdir_p!(root)
      path = Path.join(root, Path.basename(ctx.path))
      File.write!(path, binary_part(full, 0, prefix_size + tail))
      recovered = reopen(%{ctx | config: Keyword.put(ctx.config, :root, root)}, 10_000)

      try do
        assert {:ok, [^first]} = Journal.read(recovered, 1, 128, @journal_timeout)
      after
        assert {:ok, :closed} = Journal.close(recovered, @journal_timeout)
      end
    end
  end

  test "can retry a crash during torn-tail repair without losing the prefix", ctx do
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    prefix_size = File.stat!(ctx.path).size
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    torn = binary_part(File.read!(ctx.path), 0, prefix_size + 12)
    File.write!(ctx.path, torn)
    inject(ctx.run, :before_repair_publish, :kill)

    assert {:error, :unavailable} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
    assert File.read!(ctx.path) == torn
    assert {:ok, [^first]} = Journal.read(reopen(ctx), 1, 128, @journal_timeout)
    refute File.exists?(ctx.path <> ".repair")
  end

  test "uses the synced repair copy during a replacement gap", ctx do
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    prefix_size = File.stat!(ctx.path).size
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    File.write!(ctx.path, binary_part(File.read!(ctx.path), 0, prefix_size + 12))
    inject(ctx.run, :before_repair_publish, :kill)

    assert {:error, :unavailable} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
    File.rm!(ctx.path)
    assert {:ok, [^first]} = Journal.read(reopen(ctx), 1, 128, @journal_timeout)
    refute File.exists?(ctx.path <> ".repair")
  end

  test "reopening recovers the sync boundary after the writer dies during append", ctx do
    %{journal: journal, run: run} = ctx
    assert {:ok, first} = Journal.append(journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(journal)
    inject(run, :after_log, :kill)

    assert {:error, :unavailable} = Journal.append(journal, "step", %{}, @journal_timeout)
    reopened = reopen(ctx)
    assert {:ok, [^first]} = Journal.read(reopened, 1, 1, @journal_timeout)
    assert {:ok, sequence} = Journal.sync(reopened)
    assert sequence in 1..2

    assert {:ok, %Record{sequence: next}} =
             Journal.append(reopened, "step", %{}, @journal_timeout)

    assert next == sequence + 1
  end

  test "repairs a torn final record and continues the sequence", ctx do
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    prefix_size = File.stat!(ctx.path).size
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    data = File.read!(ctx.path)
    File.write!(ctx.path, binary_part(data, 0, prefix_size + 12))

    reopened = reopen(ctx)
    assert {:ok, [^first]} = Journal.read(reopened, 1, 10, @journal_timeout)
    assert File.stat!(ctx.path).size == prefix_size
    assert {:ok, %Record{sequence: 2}} = Journal.append(reopened, "step", %{}, @journal_timeout)
  end

  test "complete corrupt records are reported and left in place on an unclean open", ctx do
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    prefix_size = File.stat!(ctx.path).size - 8
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)

    <<magic::binary-size(4), _closed::binary-size(4), before::binary-size(^prefix_size),
      header::binary-size(8), 131, rest::binary>> = File.read!(ctx.path)

    damaged = <<magic::binary, 6, 7, 8, 9, before::binary, header::binary, 0, rest::binary>>
    File.write!(ctx.path, damaged)

    assert {:error, :corrupt} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
    assert File.read!(ctx.path) == damaged
    assert {:error, :corrupt} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
  end

  test "a storage sync failure retires the writer before another sync can claim durability",
       ctx do
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    assert {:ok, _} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    inject(ctx.run, :sync_io, {:error, :enospc})
    assert {:error, {:storage, :enospc}} = Journal.sync(ctx.journal)
    assert {:error, :closed} = Journal.sync(ctx.journal)
    assert {:ok, [^first]} = Journal.read(reopen(ctx), 1, 1, @journal_timeout)
  end

  test "valid ETF with an invalid envelope checksum is corrupt", ctx do
    assert {:ok, record} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    data = File.read!(ctx.path)
    damaged = :binary.replace(data, record.checksum, String.duplicate("z", 64))
    assert damaged != data
    File.write!(ctx.path, damaged)

    assert {:error, :corrupt} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
    assert File.read!(ctx.path) == damaged
  end

  test "reopening rejects a persisted run with an unsupported schema version", ctx do
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    File.rm!(ctx.path)
    future = %{ctx.run | schema_version: 2}
    checksum = :crypto.hash(:sha256, :erlang.term_to_binary(future, [:deterministic]))
    persist_fixture(ctx.path, {:run, future, checksum})

    assert {:error, :unsupported_version} =
             Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
  end

  test "reopening rejects a persisted record with an unsupported schema version", ctx do
    assert {:ok, record} = Record.new(ctx.run.id, 1, "step", %{})
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
    persist_fixture(ctx.path, %{record | schema_version: 2})

    assert {:error, :unsupported_version} =
             Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
  end

  test "disk full and permission failures are tagged", ctx do
    inject(ctx.run, :append, {:error, :enospc})

    assert {:error, {:storage, :enospc}} =
             Journal.append(ctx.journal, "step", %{}, @journal_timeout)

    assert {:ok, %Record{sequence: 1}} =
             Journal.append(ctx.journal, "step", %{}, @journal_timeout)

    inject(ctx.run, :before_sync, {:error, :enospc})
    assert {:error, {:storage, :enospc}} = Journal.sync(ctx.journal)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)

    inject(ctx.run, :open, {:error, :eacces})

    assert {:error, {:storage, :eacces}} =
             Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)

    assert {:ok, [_]} = Journal.read(reopen(ctx), 1, 10, @journal_timeout)
  end

  test "owns a path exclusively and sheds calls while the writer is busy", ctx do
    assert {:error, :already_open} = Journal.open(Disk, ctx.config, ctx.run, @journal_timeout)
    inject(ctx.run, :before_sync, {:delay, ctx.clock, 100})

    caller = Task.async(fn -> Journal.sync(ctx.journal, 20) end)
    assert :ok = Clock.Test.await_pending(ctx.clock, 1)
    assert {:error, :timeout} = Task.await(caller, @journal_timeout)
    assert {:error, :overloaded} = Journal.sync(ctx.journal)
    assert :ok = Clock.Test.advance(ctx.clock, 100)
  end

  for {point, status} <- [
        {:before_dispatch, :failed},
        {:after_external_success, :succeeded},
        {:before_sync, :unknown}
      ] do
    test "reconciles a crash at #{point} without dispatching again", ctx do
      intent = intent()
      assert {:ok, _} = Journal.record_intent(ctx.journal, intent, @journal_timeout)
      assert {:ok, 1} = Journal.sync(ctx.journal)

      owner = self()
      crash_at_boundary(unquote(point), ctx, intent)

      reopened = reopen(ctx)
      assert {:ok, [{1, ^intent}]} = Journal.list_unresolved(reopened, 1, 5, @journal_timeout)

      assert {:ok, 2} =
               Journal.reconcile(
                 reopened,
                 fn recovered ->
                   send(owner, {:checked, recovered})
                   unquote(status)
                 end,
                 @journal_timeout
               )

      assert_received {:checked, ^intent}
      assert {:ok, []} = Journal.list_unresolved(reopened, 1, 5, @journal_timeout)
      assert {:ok, :closed} = Journal.close(reopened, @journal_timeout)
      recovered = reopen(ctx)

      assert {:ok, [%Record{payload: %EffectOutcome{status: recorded}}]} =
               Journal.read(recovered, 2, 1, @journal_timeout)

      assert_reconciliation(unquote(status), recorded, intent, recovered)
      refute_received :external_success
    end
  end

  test "a retry syncs reconciliation outcomes already present after a pre-sync failure", ctx do
    intent = intent()
    assert {:ok, _} = Journal.record_intent(ctx.journal, intent, @journal_timeout)
    assert {:ok, 1} = Journal.sync(ctx.journal)
    inject(ctx.run, :before_sync, {:error, :enospc})

    assert {:error, {:storage, :enospc}} =
             Journal.reconcile(ctx.journal, fn _ -> :failed end, @journal_timeout)

    owner = self()

    checker = fn _ ->
      send(owner, :called)
      :unknown
    end

    assert {:ok, 2} = Journal.reconcile(ctx.journal, checker, @journal_timeout)
    refute_received :called
  end

  test "checker errors hold an intent and checker timeouts leave it unresolved", ctx do
    intent = intent()
    assert {:ok, _} = Journal.record_intent(ctx.journal, intent, @journal_timeout)
    owner = self()

    task =
      Task.async(fn ->
        Journal.reconcile(
          ctx.journal,
          fn _ ->
            send(owner, {:checking, self()})
            Clock.sleep(ctx.clock, 10_000)
            :failed
          end,
          100
        )
      end)

    assert_receive {:checking, checker}, @journal_timeout
    monitor = Process.monitor(checker)
    assert {:error, :timeout} = Task.await(task, @journal_timeout)
    assert_receive {:DOWN, ^monitor, :process, ^checker, _reason}, @journal_timeout
    assert {:ok, [{1, ^intent}]} = Journal.list_unresolved(ctx.journal, 1, 5, @journal_timeout)

    assert {:ok, 2} =
             Journal.reconcile(ctx.journal, fn _ -> raise "checker failed" end, @journal_timeout)

    assert {:ok, [{2, %OperatorHold{intent: ^intent}}]} =
             Journal.list_operator_holds(ctx.journal, 1, 5, @journal_timeout)
  end

  test "prunes an eligible finished run and leaves recent, unresolved or held runs intact", ctx do
    finished = Clock.system_time(ctx.clock)
    assert {:error, :retained} = Disk.close_and_prune(ctx.journal, finished, @journal_timeout)
    :ok = Clock.Test.jump(ctx.clock, -100)
    :ok = Clock.Test.advance(ctx.clock, 100)
    assert {:error, :retained} = Disk.close_and_prune(ctx.journal, finished, @journal_timeout)
    :ok = Clock.Test.advance(ctx.clock, 100)
    intent = intent()
    assert {:ok, _} = Journal.record_intent(ctx.journal, intent, @journal_timeout)

    assert {:error, :unresolved_effects} =
             Disk.close_and_prune(ctx.journal, finished, @journal_timeout)

    assert {:ok, _} =
             Journal.record_outcome(
               ctx.journal,
               %EffectOutcome{intent_id: intent.id, status: :ambiguous},
               @journal_timeout
             )

    assert {:error, :unresolved_effects} =
             Disk.close_and_prune(ctx.journal, finished, @journal_timeout)

    assert File.exists?(ctx.path)

    other = %{ctx.run | id: ID.new!("run")}
    assert {:ok, {eligible, ^other}} = Journal.open(Disk, ctx.config, other, @journal_timeout)
    assert {:ok, :pruned} = Disk.close_and_prune(eligible, finished, @journal_timeout)
    refute File.exists?(Path.join(ctx.config[:root], other.id <> ".log"))
    assert {:error, :closed} = Journal.sync(eligible)
  end

  test "a denied prune leaves the closed log available to retry", ctx do
    finished = Clock.system_time(ctx.clock)
    :ok = Clock.Test.advance(ctx.clock, 100)
    assert {:ok, first} = Journal.append(ctx.journal, "step", %{}, @journal_timeout)
    inject(ctx.run, :prune, {:error, :eacces})

    assert {:error, {:storage, :eacces}} =
             Disk.close_and_prune(ctx.journal, finished, @journal_timeout)

    assert {:error, :closed} = Journal.sync(ctx.journal)
    reopened = reopen(ctx)
    assert {:ok, [^first]} = Journal.read(reopened, 1, 1, @journal_timeout)
    assert {:ok, :pruned} = Disk.close_and_prune(reopened, finished, @journal_timeout)
  end

  if match?({:win32, _}, :os.type()) do
    test "retries a Windows sharing violation during removal", ctx do
      finished = Clock.system_time(ctx.clock)
      :ok = Clock.Test.advance(ctx.clock, 100)
      inject(ctx.run, :remove, {:error, :ebusy})

      task = Task.async(fn -> Disk.close_and_prune(ctx.journal, finished, @journal_timeout) end)
      assert :ok = Clock.Test.await_pending(ctx.clock, 1)
      assert File.exists?(ctx.path)
      assert :ok = Clock.Test.advance(ctx.clock, 2)
      assert {:ok, :pruned} = Task.await(task, @journal_timeout)
      refute File.exists?(ctx.path)
    end
  end

  defp crash_at_boundary(:before_sync, ctx, intent) do
    durable = File.read!(ctx.path)

    assert {:ok, _} =
             Journal.record_outcome(
               ctx.journal,
               %EffectOutcome{intent_id: intent.id, status: :succeeded},
               @journal_timeout
             )

    inject(ctx.run, :before_sync, :kill)
    assert {:error, :unavailable} = Journal.sync(ctx.journal)

    # OTP can flush on owner exit. Restore the bytes known durable before the
    # fault to model loss of an unsynced outcome on power interruption.
    assert {:ok, :closed} = Journal.close(reopen(ctx), @journal_timeout)
    File.write!(ctx.path, durable)
  end

  defp crash_at_boundary(point, ctx, intent) do
    owner = self()
    Fault.inject([:journal_test, point], :kill)

    task =
      Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
        :ok = Fault.point([:journal_test, :before_dispatch])
        send(owner, :external_success)
        :ok = Fault.point([:journal_test, :after_external_success])

        Journal.record_outcome(
          ctx.journal,
          %EffectOutcome{intent_id: intent.id, status: :succeeded},
          @journal_timeout
        )
      end)

    assert {:exit, :killed} = Task.yield(task, @journal_timeout)

    if point == :after_external_success do
      assert_received :external_success
    else
      refute_received :external_success
    end

    assert {:ok, :closed} = Journal.close(ctx.journal, @journal_timeout)
  end

  defp assert_reconciliation(:unknown, recorded, intent, journal) do
    assert recorded == :ambiguous

    assert {:ok, [{2, %OperatorHold{intent: ^intent}}]} =
             Journal.list_operator_holds(journal, 1, 5, @journal_timeout)
  end

  defp assert_reconciliation(expected, recorded, _intent, journal) do
    assert recorded == expected
    assert {:ok, []} = Journal.list_operator_holds(journal, 1, 5, @journal_timeout)
  end

  defp stop_writer(run) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(AB.Journal.Writers),
        AB.Observe.Label.get(pid) == {:ab, :journal_writer, run.id} do
      DynamicSupervisor.terminate_child(AB.Journal.Writers, pid)
    end
  end

  defp reopen(ctx, timeout \\ @journal_timeout) do
    assert {:ok, {journal, stored}} = Journal.open(Disk, ctx.config, ctx.run, timeout)
    assert stored == ctx.run
    journal
  end

  defp persist_fixture(path, term) do
    name = make_ref()
    assert {:ok, ^name} = :disk_log.open(name: name, file: String.to_charlist(path))

    try do
      assert :ok = :disk_log.log(name, term)
      assert :ok = :disk_log.sync(name)
    after
      assert :ok = :disk_log.close(name)
    end
  end

  defp intent, do: %EffectIntent{id: ID.new!("effect"), operation: "tool.call", arguments: %{}}

  defp inject(run, point, action) do
    ref =
      Fault.inject([:journal, point], action,
        scope: :global,
        when: fn metadata -> metadata.run_id == run.id end,
        times: 1
      )

    on_exit(fn -> Fault.clear(ref) end)
  end
end
