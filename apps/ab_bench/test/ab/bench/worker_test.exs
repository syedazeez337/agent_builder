defmodule AB.Bench.WorkerTest do
  use ExUnit.Case, async: false

  alias AB.Bench.{Admission, Report, State, Worker, Workspace}

  @event_timeout 30_000

  defmodule BlockingAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def index(_root) do
      if pid = Agent.get(AB.Bench.WorkerTest.Owner, & &1) do
        send(pid, {:fixture_worker, self()})
      end

      receive do
        :release -> {:error, :stopped}
      after
        10_000 -> {:error, :unreleased}
      end
    end

    @impl true
    def refresh(index, _changes), do: {:ok, index}

    @impl true
    def query(_index, _query), do: {:ok, []}

    @impl true
    def close(_index), do: :ok
  end

  test "repeated worker kills leave the supervised pool available" do
    for _ <- 1..6 do
      assert {:error, :worker_killed} =
               Worker.run(:accuracy, "crash", 1_000, fn -> Process.exit(self(), :kill) end)

      assert {:error, :worker_exit} = Worker.run(:accuracy, "exit", 1_000, fn -> exit(:boom) end)

      assert {:ok, {:ab, :bench_worker, {:accuracy, "next"}}} =
               Worker.run(:accuracy, "next", 1_000, fn -> {:ok, Process.get_label(self())} end)
    end
  end

  test "times out and kills blocked work" do
    owner = self()

    assert {:error, :timeout} =
             Worker.run(:accuracy, "blocked", 250, fn ->
               send(owner, {:started, self()})
               await_release()
             end)

    assert_received {:started, pid}
    refute Process.alive?(pid)
    assert :ok = Worker.run(:accuracy, "next", 1_000, fn -> :ok end)
  end

  test "a killed caller stops its worker immediately even with a long deadline" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:prepare, :scale, 45_000, fn ->
          send(owner, {:started, self()})
          await_release()
        end)
      end)

    assert_receive {:started, pid}, 1_000
    worker = Process.monitor(pid)
    Process.exit(caller.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, 1_000)
    assert_receive {:DOWN, ^worker, :process, ^pid, :killed}, 1_000
  end

  test "repeated killed callers never exhaust AB.Bench.Workers slots" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    for i <- 1..3 do
      caller =
        Task.Supervisor.async_nolink(supervisor, fn ->
          Worker.run(:prepare, "orphan-#{i}", 45_000, fn ->
            send(owner, {:orphan, i, self()})
            await_release()
          end)
        end)

      assert_receive {:orphan, ^i, pid}, 1_000
      worker = Process.monitor(pid)
      Process.exit(caller.pid, :kill)
      assert {:exit, :killed} = Task.yield(caller, 1_000)
      assert_receive {:DOWN, ^worker, :process, ^pid, :killed}, 1_000
    end

    wait_for(fn -> DynamicSupervisor.count_children(AB.Bench.Workers).active == 0 end)
    assert :ok = Worker.run(:prepare, "after-orphans", 1_000, fn -> :ok end)
  end

  test "rejects concurrent admission without waiting for the active run" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, _} = Registry.register(AB.Bench.Registry, :run, nil)
        send(owner, :admitted)
        await_release()
      end)

    assert_receive :admitted, 1_000
    assert {:error, :overloaded} = AB.Bench.run()
    send(task.pid, :release)
    assert {:ok, :ok} = Task.yield(task, 1_000)
  end

  test "a worker pool crash preserves the active admission lock" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease} = Admission.acquire()

        try do
          send(owner, :admitted)

          worker_result =
            Worker.run(
              :accuracy,
              "pool-crash",
              5_000,
              fn ->
                send(owner, {:worker, self()})
                await_release()
              end,
              lease: lease
            )

          send(owner, {:caller_result, worker_result})
          await_release()
        after
          Admission.release(lease)
        end
      end)

    assert_receive :admitted, 1_000
    assert_receive {:worker, worker_pid}, 1_000
    worker_mon = Process.monitor(worker_pid)
    old_workers = Process.whereis(AB.Bench.Workers)
    old_registry = Process.whereis(AB.Bench.Registry)
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)

    Process.exit(old_workers, :kill)

    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, _reason}, 1_000
    assert_receive {:caller_result, {:error, _reason}}, 1_000
    wait_restarted(%{AB.Bench.Workers => old_workers})

    assert Process.whereis(AB.Bench.Registry) == old_registry
    assert Process.whereis(AB.Bench.Admission) == old_admission
    assert Process.whereis(AB.Bench.Watcher) == old_watcher
    assert {:error, :overloaded} = AB.Bench.run()

    send(caller.pid, :release)
    assert {:ok, :ok} = Task.yield(caller, 1_000)
    assert :ok = Worker.run(:accuracy, "after-pool-crash", 1_000, fn -> :ok end)
  end

  @tag :tmp_dir
  test "missing Registry does not raise in after and skips later stages", %{tmp_dir: root} do
    owner = self()
    start_owner_agent(owner)
    supervisor = start_supervised!(Task.Supervisor)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        AB.Bench.run(tmp_dir: root, adapter: BlockingAdapter)
      end)

    assert_receive {:fixture_worker, worker_pid}, 1_000

    try do
      assert :ok = Supervisor.terminate_child(AB.Bench.Supervisor, AB.Bench.Registry)
      send(worker_pid, :release)

      assert {:ok, {:ok, report}} = Task.yield(caller, 5_000)
      assert report.status == :failed
      assert report.cleanup == :passed
      assert File.ls!(root) == []

      assert [elixir_fixture, erlang_fixture, mixed_fixture] = report.accuracy.fixtures
      assert erlang_fixture.error == :worker_unavailable
      assert erlang_fixture.incremental_matches_rebuild == nil
      assert mixed_fixture.error == :worker_unavailable
      assert mixed_fixture.incremental_matches_rebuild == nil
      assert Map.has_key?(elixir_fixture, :incremental_matches_rebuild)

      assert {:ok, json} = Report.json(report)
      assert {:ok, decoded} = JSON.decode(json)

      for fixture <- decoded["accuracy"]["fixtures"] do
        assert Map.has_key?(fixture, "incremental_matches_rebuild")
      end

      refute_received {:fixture_worker, _}
    after
      _ = Supervisor.restart_child(AB.Bench.Supervisor, AB.Bench.Registry)
      wait_for(fn -> is_pid(Process.whereis(AB.Bench.Registry)) end)
    end
  end

  @tag :capture_log
  test "chaos: supervision tree recovers when supervised children restart under load" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    victims = [
      AB.Bench.Workers,
      AB.Bench.Watcher,
      AB.Bench.Admission,
      AB.Bench.Registry,
      AB.Bench.Cleanups
    ]

    for _round <- 1..2, victim <- victims do
      callers =
        for i <- 1..2 do
          Task.Supervisor.async_nolink(supervisor, fn ->
            Worker.run(:accuracy, "chaos-#{i}", 5_000, fn ->
              send(owner, {:chaos_worker, i, self()})
              await_release()
            end)
          end)
        end

      monitors =
        for i <- 1..2 do
          assert_receive {:chaos_worker, ^i, worker_pid}, 1_000
          {worker_pid, Process.monitor(worker_pid)}
        end

      assert {:error, :overloaded} = Worker.run(:accuracy, "third", 1_000, fn -> :ok end)

      restarted =
        case victim do
          AB.Bench.Workers ->
            [AB.Bench.Workers]

          AB.Bench.Watcher ->
            [AB.Bench.Watcher, AB.Bench.Workers]

          AB.Bench.Admission ->
            [AB.Bench.Admission, AB.Bench.Watcher, AB.Bench.Workers]

          AB.Bench.Registry ->
            [AB.Bench.Registry, AB.Bench.Admission, AB.Bench.Watcher, AB.Bench.Workers]

          AB.Bench.Cleanups ->
            [
              AB.Bench.Cleanups,
              AB.Bench.Registry,
              AB.Bench.Admission,
              AB.Bench.Watcher,
              AB.Bench.Workers
            ]
        end

      before_pids = Map.new(restarted, &{&1, Process.whereis(&1)})
      preserved = Map.new(victims -- restarted, &{&1, Process.whereis(&1)})

      if victim == AB.Bench.Registry do
        :ok = Supervisor.stop(before_pids[victim], :shutdown, 5_000)
      else
        Process.exit(before_pids[victim], :kill)
      end

      for {worker_pid, mon} <- monitors do
        assert_receive {:DOWN, ^mon, :process, ^worker_pid, _reason}, 1_000
      end

      for caller <- callers do
        assert {:ok, {:error, _reason}} = Task.yield(caller, 2_000)
      end

      wait_restarted(before_pids)

      for {name, pid} <- preserved do
        assert Process.whereis(name) == pid
      end

      assert :ok = Worker.run(:accuracy, "chaos-recovered", 1_000, fn -> :ok end)
      wait_for(fn -> DynamicSupervisor.count_children(AB.Bench.Workers).active == 0 end)
    end
  end

  test "bounds worker startup when AB.Bench.Workers is suspended and skips stale starts" do
    owner = self()
    workers_pid = Process.whereis(AB.Bench.Workers)
    :ok = :sys.suspend(workers_pid)

    try do
      assert {:error, :timeout} =
               Worker.run(:accuracy, "suspended", 50, fn ->
                 send(owner, :late_worker_ran)
                 :ok
               end)
    after
      :ok = :sys.resume(workers_pid)
    end

    assert :ok = Worker.run(:accuracy, "recovered", 1_000, fn -> :ok end)
    refute_received :late_worker_ran
  end

  @tag :capture_log
  test "enforces per-stage max_heap_size including off-heap binaries" do
    assert Worker.max_heap_words(:index) > Worker.max_heap_words(:prepare)
    assert Worker.max_heap_words(:open_file) > Worker.max_heap_words(:prepare)
    assert Worker.max_heap_words(:render_graph) > Worker.max_heap_words(:prepare)

    expected = Worker.max_heap_words(:open_file)

    assert {:max_heap_size,
            %{
              size: ^expected,
              kill: true,
              error_logger: true,
              include_shared_binaries: true
            }} =
             Worker.run(:open_file, "heap-config", 1_000, fn ->
               Process.info(self(), :max_heap_size)
             end)

    assert {:error, :worker_killed} =
             Worker.run(
               :accuracy,
               "heap-list",
               2_000,
               fn ->
                 big = Enum.to_list(1..500_000)
                 {:ok, length(big)}
               end,
               max_heap_words: 50_000
             )

    assert {:error, :worker_killed} =
             Worker.run(
               :open_file,
               "heap-binary",
               2_000,
               fn ->
                 big = :binary.copy(<<0>>, 16 * 1024 * 1024)
                 :erlang.garbage_collect()
                 {:ok, byte_size(big)}
               end,
               max_heap_words: 100_000
             )

    assert {:error, :invalid_options} =
             Worker.run(:accuracy, "bad-heap", 1_000, fn -> :ok end, max_heap_words: 0)

    assert :ok = Worker.run(:accuracy, "after-heap", 1_000, fn -> :ok end)
  end

  test "sanitizes exceptions and emits bounded stage and run telemetry metadata" do
    owner = self()
    handler = make_ref()

    assert :ok =
             :telemetry.attach_many(
               handler,
               [[:ab, :bench, :stage], [:ab, :bench, :run]],
               &__MODULE__.capture_event/4,
               owner
             )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :worker_exception} =
             Worker.run(:accuracy, "raises", 1_000, fn -> raise "adapter exception text" end)

    expected_heap = Worker.max_heap_words(:accuracy)

    assert_received {:stage, %{duration: duration},
                     %{
                       stage: :accuracy,
                       workload: "raises",
                       status: :worker_exception,
                       max_heap_words: ^expected_heap
                     }}

    assert duration >= 0

    assert {:error, :invalid_options} = AB.Bench.run(unknown: true)
    assert_received {:run, %{duration: run_duration}, %{status: :error}}
    assert run_duration >= 0
  end

  test "timed-out admission request never acquires the lock after Admission resumes" do
    admission_pid = Process.whereis(AB.Bench.Admission)
    :ok = :sys.suspend(admission_pid)

    try do
      assert {:error, :timeout} = Admission.acquire(50)
    after
      :ok = :sys.resume(admission_pid)
    end

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease)
  end

  test "restarting Admission invalidates a stale lease so callers cannot overlap" do
    assert {:ok, stale_lease} = Admission.acquire()
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)

    Process.exit(old_admission, :kill)

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    caller_b =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease_b} = Admission.acquire()

        try do
          send(owner, :caller_b_admitted)

          Worker.run(
            :accuracy,
            "caller-b",
            2_000,
            fn ->
              send(owner, {:caller_b_worker, self()})
              await_release()
            end,
            lease: lease_b
          )
        after
          Admission.release(lease_b)
        end
      end)

    assert_receive :caller_b_admitted, 1_000
    assert_receive {:caller_b_worker, caller_b_worker}, 1_000

    assert {:error, :worker_unavailable} =
             Worker.run(
               :accuracy,
               "stale-caller-a",
               1_000,
               fn ->
                 send(owner, :stale_ran)
                 :ok
               end,
               lease: stale_lease
             )

    refute_received :stale_ran
    send(caller_b_worker, :release)
    assert {:ok, :ok} = Task.yield(caller_b, 2_000)
  end

  @tag :tmp_dir
  test "a killed caller cleans up its scratch workspace automatically", %{tmp_dir: root} do
    owner = self()
    start_owner_agent(owner)
    supervisor = start_supervised!(Task.Supervisor)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        AB.Bench.run(tmp_dir: root, adapter: BlockingAdapter)
      end)

    assert_receive {:fixture_worker, worker_pid}, @event_timeout
    worker_mon = Process.monitor(worker_pid)
    caller_pid = caller.pid

    assert [{lease, ^caller_pid, scratch, :active, _}] =
             Enum.filter(State.list_workspaces(), fn {_, pid, _, _, _} -> pid == caller_pid end)

    assert Path.dirname(scratch) == Path.expand(root)
    assert File.dir?(scratch)

    Process.exit(caller.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, @event_timeout)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, @event_timeout
    wait_workspace_removed(lease, scratch)
  end

  test "stage timeout closes an adapter handle registered with Watcher before returning" do
    owner = self()

    defmodule HangingCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(_root), do: {:ok, {:handle, :hanging}}

      @impl true
      def query(_index, _query) do
        receive do
          :never -> {:ok, []}
        after
          10_000 -> {:ok, []}
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def close({:handle, :hanging}) do
        if pid = Agent.get(AB.Bench.WorkerTest.Owner, & &1) do
          send(pid, :handle_closed_on_timeout)
        end

        :ok
      end
    end

    start_owner_agent(owner)

    assert {:error, :timeout} =
             Worker.run(:accuracy, "timeout-close", 250, fn ->
               {:ok, handle} = HangingCloseAdapter.index("/unused")
               AB.Bench.Watcher.set_handle(HangingCloseAdapter, handle)
               HangingCloseAdapter.query(handle, %{kind: :definition, input: "X.a/0"})
             end)

    assert_received :handle_closed_on_timeout
  end

  @tag :capture_log
  test "killing Watcher still triggers handle cleanup on restart via AB.Bench.State" do
    owner = self()
    start_owner_agent(owner)
    supervisor = start_supervised!(Task.Supervisor)

    defmodule WatcherKillCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close({:handle, :watcher_kill}) do
        if pid = Agent.get(AB.Bench.WorkerTest.Owner, & &1) do
          send(pid, :closed_after_watcher_kill)
        end

        :ok
      end
    end

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:accuracy, "watcher-kill", 5_000, fn ->
          AB.Bench.Watcher.set_handle(WatcherKillCloseAdapter, {:handle, :watcher_kill})
          send(owner, {:handle_registered, self()})
          await_release()
        end)
      end)

    assert_receive {:handle_registered, worker_pid}, 2_000
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    Process.exit(old_watcher, :kill)

    wait_restarted(%{AB.Bench.Watcher => old_watcher, AB.Bench.Workers => old_workers})
    assert :ok = AB.Bench.Watcher.await_cleanup(worker_pid, 5_000)
    assert_received :closed_after_watcher_kill
    assert {:ok, {:error, _reason}} = Task.yield(caller, 5_000)
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :tmp_dir
  test "suspended Cleanups pools do not block Admission or Watcher callbacks (W8)", %{
    tmp_dir: root
  } do
    cleanups_pid = Process.whereis(AB.Bench.Cleanups)
    handle_cleanups_pid = Process.whereis(AB.Bench.HandleCleanups)
    scratch = Path.join(root, "non-blocking-cleanup")
    File.mkdir_p!(scratch)

    defmodule QuickCloseAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def close(_handle), do: :ok
    end

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.register_workspace(lease, scratch)

    :ok = :sys.suspend(cleanups_pid)
    :ok = :sys.suspend(handle_cleanups_pid)

    try do
      # Releasing a lease with a registered workspace must not block Admission.
      t0 = System.monotonic_time(:millisecond)
      assert :ok = Admission.release(lease)
      assert {:ok, lease2} = Admission.acquire(200)
      assert System.monotonic_time(:millisecond) - t0 < 250

      # Triggering a dead handle cleanup in Watcher must not block Watcher.watch/4.
      dead_worker = spawn(fn -> :ok end)
      wait_for(fn -> not Process.alive?(dead_worker) end)
      AB.Bench.State.put_handle(dead_worker, self(), lease2, QuickCloseAdapter, :h)
      send(Process.whereis(AB.Bench.Watcher), :retry_cleanups)

      t1 = System.monotonic_time(:millisecond)
      deadline = System.monotonic_time(:millisecond) + 1_000
      assert :ok = AB.Bench.Watcher.watch(self(), self(), deadline, lease2)
      assert System.monotonic_time(:millisecond) - t1 < 250

      assert :ok = Admission.release(lease2)
    after
      :ok = :sys.resume(handle_cleanups_pid)
      :ok = :sys.resume(cleanups_pid)

      wait_for(
        fn ->
          AB.Bench.State.handle_count() == 0 and AB.Bench.State.workspace_count() == 0
        end,
        System.monotonic_time(:millisecond) + 3_000
      )

      _ = File.rm_rf(scratch)
    end
  end

  @tag :capture_log
  test "retries transient close/1 failures and preserves recovery tables across Cleanups kill (W1, W6)" do
    owner = self()
    start_owner_agent(owner)
    attempts = :counters.new(1, [])
    supervisor = start_supervised!(Task.Supervisor)

    defmodule TransientCloseAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def index(_root), do: {:ok, :unused}
      @impl true
      def refresh(index, _changes), do: {:ok, index}
      @impl true
      def query(_index, _query), do: {:ok, []}

      @impl true
      def close(counter) do
        :counters.add(counter, 1, 1)
        count = :counters.get(counter, 1)

        if count == 1 do
          {:error, :ebusy}
        else
          send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:closed_on_attempt, count})
          :ok
        end
      end
    end

    # Synchronous close/1 failure inside a normal worker exit must finish Watcher
    # retry BEFORE Worker.run/5 returns.
    assert :done =
             Worker.run(:accuracy, "transient-sync-close", 5_000, fn ->
               AB.Bench.Watcher.set_handle(TransientCloseAdapter, attempts)
               assert {:error, _} = AB.Bench.Accuracy.close(TransientCloseAdapter, attempts)
               :done
             end)

    assert_received {:closed_on_attempt, 2}
    assert AB.Bench.State.handle_count() == 0

    # Killing Cleanups preserves Supervisor-owned ETS tables and closes registered handles after restart.
    attempts2 = :counters.new(1, [])

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:accuracy, "cleanups-kill", 5_000, fn ->
          AB.Bench.Watcher.set_handle(TransientCloseAdapter, attempts2)
          send(owner, {:cleanups_handle_registered, self()})
          await_release()
        end)
      end)

    assert_receive {:cleanups_handle_registered, worker_pid}, 2_000
    old_cleanups = Process.whereis(AB.Bench.Cleanups)
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    Process.exit(old_cleanups, :kill)

    wait_restarted(%{
      AB.Bench.Cleanups => old_cleanups,
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    assert :ok = AB.Bench.Watcher.await_cleanup(worker_pid, 5_000)
    assert_received {:closed_on_attempt, 2}
    assert {:ok, {:error, _reason}} = Task.yield(caller, 5_000)
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :capture_log
  test "Registry partition kill with active lease kills worker before a second caller can be admitted (W1)" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    caller1 =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {:ok, lease} = Admission.acquire(1_000)
        send(owner, {:leased, lease})

        try do
          Worker.run(
            :accuracy,
            "partition-victim",
            5_000,
            fn ->
              send(owner, {:partition_worker, self()})
              await_release()
            end,
            lease: lease
          )
        after
          Admission.release(lease)
        end
      end)

    assert_receive {:leased, _lease}, 1_000
    assert_receive {:partition_worker, worker_pid}, 1_000
    worker_mon = Process.monitor(worker_pid)
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)

    # Suspend the Registry supervisor before killing its partition child so the
    # partition stays down deterministically while caller2 starts acquiring.
    registry_pid = Process.whereis(AB.Bench.Registry)

    partition_pid =
      AB.Bench.Registry
      |> Supervisor.which_children()
      |> Enum.find_value(fn {_id, pid, :worker, _mods} -> if is_pid(pid), do: pid end)

    assert is_pid(registry_pid)
    assert is_pid(partition_pid)
    partition_mon = Process.monitor(partition_pid)
    handler_id = {:observe_acquire_retry, make_ref()}

    :ok = :sys.suspend(registry_pid)

    {caller2, new_admission} =
      try do
        Process.exit(partition_pid, :kill)
        assert_receive {:DOWN, ^partition_mon, :process, ^partition_pid, :killed}, 2_000

        # First worker must die before a second caller can acquire a lease (zero overlap).
        assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, _reason}, 2_000

        wait_restarted(%{
          AB.Bench.Admission => old_admission,
          AB.Bench.Watcher => old_watcher,
          AB.Bench.Workers => old_workers
        })

        new_admission = Process.whereis(AB.Bench.Admission)

        debug_fun = fn
          count, {:in, {:"$gen_call", _, {:acquire, _, _, _, _}}}, _name ->
            next = count + 1
            if next == 2, do: send(owner, :acquire_retried)
            next

          count, _event, _name ->
            count
        end

        :ok = :sys.install(new_admission, {handler_id, debug_fun, 0})

        try do
          caller2 =
            Task.Supervisor.async_nolink(supervisor, fn ->
              case Admission.acquire(3_000) do
                {:ok, lease2} ->
                  valid? = Admission.valid_lease?(self(), lease2)
                  assert :ok = Admission.release(lease2)
                  {:ok, lease2, valid?}

                other ->
                  other
              end
            end)

          assert_receive :acquire_retried, 1_500
          assert Process.whereis(AB.Bench.Admission) == new_admission
          refute Process.alive?(partition_pid)
          {caller2, new_admission}
        after
          if Process.alive?(new_admission), do: _ = :sys.remove(new_admission, handler_id)
        end
      after
        :ok = :sys.resume(registry_pid)
      end

    assert {:ok, {:ok, lease2, true}} = Task.yield(caller2, 4_000)
    assert is_reference(lease2)
    assert Process.whereis(AB.Bench.Admission) == new_admission
    refute Process.alive?(worker_pid)
    assert {:ok, {:error, _reason}} = Task.yield(caller1, 2_000)
  end

  @tag :tmp_dir
  test "failed workspace cleanup transitions to pending retries and clears ETS state", %{
    tmp_dir: root
  } do
    assert {:ok, lease} = Admission.acquire(1_000)
    scratch = Path.join(root, "pending-cleanup")
    File.mkdir_p!(scratch)
    Admission.register_workspace(lease, scratch)

    # Release without clear_workspace/1 (simulating a failed foreground cleanup).
    assert :ok = Admission.release(lease)

    wait_for(
      fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
      System.monotonic_time(:millisecond) + 3_000
    )
  end

  @tag :capture_log
  test "Watcher restart does not start a second concurrent close/1 for an in-flight cleanup (W1)" do
    owner = self()
    start_owner_agent(owner)
    close_calls = :counters.new(1, [])
    supervisor = start_supervised!(Task.Supervisor)

    defmodule BlockingCloseAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def index(_root), do: {:ok, :unused}
      @impl true
      def refresh(index, _changes), do: {:ok, index}
      @impl true
      def query(_index, _query), do: {:ok, []}

      @impl true
      def close(counter) do
        :counters.add(counter, 1, 1)
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:blocking_close_started, self()})

        receive do
          :finish_close -> :ok
        after
          5_000 -> :ok
        end
      end
    end

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:accuracy, "no-dup-close", 5_000, fn ->
          AB.Bench.Watcher.set_handle(BlockingCloseAdapter, close_calls)
          send(owner, {:worker_ready, self()})
          await_release()
        end)
      end)

    assert_receive {:worker_ready, worker_pid}, 2_000
    Process.exit(worker_pid, :kill)
    assert_receive {:blocking_close_started, cleanup_pid}, 5_000

    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    Process.exit(old_watcher, :kill)
    wait_restarted(%{AB.Bench.Watcher => old_watcher, AB.Bench.Workers => old_workers})

    # Re-attached cleanup task must not trigger a second concurrent close/1.
    refute_receive {:blocking_close_started, _}, 200
    assert :counters.get(close_calls, 1) == 1

    send(cleanup_pid, :finish_close)
    assert :ok = AB.Bench.Watcher.await_cleanup(worker_pid, 5_000)
    assert {:ok, {:error, _}} = Task.yield(caller, 5_000)
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :tmp_dir
  @tag :capture_log
  test "Admission restart re-monitors active workspaces and cleans them if caller later dies (W1)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    scratch = Path.join(root, "active-after-restart")
    File.mkdir_p!(scratch)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {:ok, lease} = Admission.acquire(1_000)
        Admission.register_workspace(lease, scratch)
        send(owner, {:active_caller, self()})
        await_release()
      end)

    assert_receive {:active_caller, caller_pid}, 1_000
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    Process.exit(old_admission, :kill)

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    # Kill caller after Admission restarted; re-attached monitor must reclaim the workspace.
    Process.exit(caller_pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, 1_000)

    wait_for(
      fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
      System.monotonic_time(:millisecond) + 3_000
    )
  end

  @tag :tmp_dir
  test "pending workspace cleanup with suspended Cleanups pool exhausts retries without unbounded mailbox (W8)",
       %{tmp_dir: root} do
    cleanups_pid = Process.whereis(AB.Bench.Cleanups)
    scratch = Path.join(root, "suspended-pending")
    File.mkdir_p!(scratch)
    assert {:ok, lease} = Admission.acquire(1_000)
    Admission.register_workspace(lease, scratch)

    :ok = :sys.suspend(cleanups_pid)

    try do
      assert :ok = Admission.release(lease)

      wait_for(
        fn -> match?({_, ^scratch, :retained, _}, AB.Bench.State.get_workspace(lease)) end,
        System.monotonic_time(:millisecond) + 5_000
      )

      {:message_queue_len, qlen} = Process.info(cleanups_pid, :message_queue_len)
      assert qlen <= 16
    after
      :ok = :sys.resume(cleanups_pid)
      send(Process.whereis(AB.Bench.Admission), :retry_retained)

      wait_for(
        fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
        System.monotonic_time(:millisecond) + 5_000
      )

      _ = File.rm_rf(scratch)
    end
  end

  @tag :tmp_dir
  test "permanent handle close failure preserves workspace even after Admission.release/1 (W1, W6)",
       %{tmp_dir: root} do
    defmodule AlwaysFailCloseAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def close(_handle), do: {:error, :ebusy}
    end

    scratch = Path.join(root, "preserve-on-close-fail")
    File.mkdir_p!(scratch)
    marker = Path.join(scratch, "keep.txt")
    File.write!(marker, "still open")

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.register_workspace(lease, scratch)

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)
    AB.Bench.State.put_handle(dead_worker, self(), lease, AlwaysFailCloseAdapter, :stuck)

    try do
      assert {:error, :handle_close_failed} = AB.Bench.Watcher.await_lease_cleanups(lease, 5_000)
      assert :ok = Admission.release(lease)

      wait_for(
        fn -> match?({_, ^scratch, :retained, _}, AB.Bench.State.get_workspace(lease)) end,
        System.monotonic_time(:millisecond) + 2_000
      )

      assert File.exists?(marker)
    after
      send(Process.whereis(AB.Bench.Admission), :retry_retained)

      wait_for(
        fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
        System.monotonic_time(:millisecond) + 5_000
      )
    end
  end

  test "timed-out cleanup start under suspended HandleCleanups never runs concurrent duplicate close/1 (W8)" do
    cleanups_pid = Process.whereis(AB.Bench.HandleCleanups)
    close_calls = :counters.new(1, [])
    owner = self()
    start_owner_agent(owner)

    defmodule SingleCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(counter) do
        :counters.add(counter, 1, 1)
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), :single_close_ran)
        :ok
      end
    end

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)

    :ok = :sys.suspend(cleanups_pid)

    try do
      AB.Bench.State.put_handle(dead_worker, self(), nil, SingleCloseAdapter, close_calls)
      send(Process.whereis(AB.Bench.Watcher), :retry_cleanups)

      # Wait past the 500ms cleanup start timeout so Watcher cancels the first claim.
      wait_for(
        fn ->
          case AB.Bench.State.get_handle(dead_worker) do
            {_, _, _, _, attempts, _} -> attempts >= 1
            nil -> false
          end
        end,
        System.monotonic_time(:millisecond) + 2_000
      )
    after
      :ok = :sys.resume(cleanups_pid)
    end

    assert :ok = AB.Bench.Watcher.await_cleanup(dead_worker, 5_000)
    assert_received :single_close_ran
    refute_receive :single_close_ran, 200
    assert :counters.get(close_calls, 1) == 1
    assert AB.Bench.State.handle_count() == 0
  end

  test "dedicated HandleCleanups closes handles even when workspace Cleanups is suspended (W8)" do
    cleanups_pid = Process.whereis(AB.Bench.Cleanups)
    owner = self()
    start_owner_agent(owner)

    defmodule DedicatedPoolAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:isolated_handle) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), :isolated_handle_closed)
        :ok
      end
    end

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)

    :ok = :sys.suspend(cleanups_pid)

    try do
      AB.Bench.State.put_handle(dead_worker, self(), nil, DedicatedPoolAdapter, :isolated_handle)
      send(Process.whereis(AB.Bench.Watcher), :retry_cleanups)
      assert :ok = AB.Bench.Watcher.await_cleanup(dead_worker, 5_000)
      assert_received :isolated_handle_closed
      assert AB.Bench.State.handle_count() == 0
    after
      :ok = :sys.resume(cleanups_pid)
    end
  end

  test "large adapter handle exceeding Watcher heap limit closes without killing Watcher (W8)" do
    owner = self()
    start_owner_agent(owner)
    supervisor = start_supervised!(Task.Supervisor)
    watcher_before = Process.whereis(AB.Bench.Watcher)

    defmodule LargeHandleAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(big_tuple) when is_tuple(big_tuple) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:large_closed, tuple_size(big_tuple)})
        :ok
      end
    end

    # 8.5M words exceeds Watcher's 8M-word max_heap_size, while fitting in HandleCleanups' 32M-word task.
    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:index, "large-handle", 10_000, fn ->
          big_handle = Tuple.duplicate(0, 8_500_000)
          AB.Bench.Watcher.set_handle(LargeHandleAdapter, big_handle)
          send(owner, {:large_registered, self()})
          await_release()
        end)
      end)

    assert_receive {:large_registered, worker_pid}, 10_000
    Process.exit(worker_pid, :kill)

    assert {:ok, {:error, :worker_killed}} = Task.yield(caller, 10_000)
    assert :ok = AB.Bench.Watcher.await_cleanup(worker_pid, 10_000)
    assert_received {:large_closed, 8_500_000}
    assert Process.whereis(AB.Bench.Watcher) == watcher_before
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :tmp_dir
  @tag :capture_log
  test "Admission restart followed by release/1 cleans up an active caller's workspace (W1)",
       %{tmp_dir: root} do
    scratch = Path.join(root, "release-after-restart")
    File.mkdir_p!(scratch)

    assert {:ok, lease} = Admission.acquire(@event_timeout)
    assert :ok = Admission.register_workspace(lease, scratch, @event_timeout)

    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    admission_mon = Process.monitor(old_admission)
    Process.exit(old_admission, :kill)
    assert_receive {:DOWN, ^admission_mon, :process, ^old_admission, :killed}, @event_timeout

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    assert :ok = Admission.release(lease)

    wait_workspace_removed(lease, scratch)
  end

  @tag :tmp_dir
  test "Admission.acquire bounds mailbox under stall and AB.Bench.run creates no workspace (W8)",
       %{tmp_dir: root} do
    admission_pid = Process.whereis(AB.Bench.Admission)
    :ok = :sys.suspend(admission_pid)

    try do
      for i <- 1..32, do: send(admission_pid, {:flood, i})
      assert {:error, :overloaded} = Admission.acquire(100)
      assert {:error, :overloaded} = AB.Bench.run(tmp_dir: root)
      {:message_queue_len, qlen} = Process.info(admission_pid, :message_queue_len)
      assert qlen == 32
    after
      :ok = :sys.resume(admission_pid)
    end

    assert File.ls!(root) == []
  end

  @tag :tmp_dir
  test "AB.Bench.run creates no workspace directory when workspace registration times out (W8)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    admission_pid = Process.whereis(AB.Bench.Admission)
    handler_id = {:block_reserve, make_ref()}

    debug_fun = fn
      :armed, {:in, {:"$gen_call", _, {:reserve_workspace, _, lease, _, _}}}, _name ->
        send(owner, {:reserve_blocked, lease})

        receive do
          :unblock_reserve -> :done
        after
          @event_timeout -> :done
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(admission_pid, {handler_id, debug_fun, :armed}, @event_timeout)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        receive do
          :run -> AB.Bench.run(tmp_dir: root)
        after
          @event_timeout -> exit(:run_not_signalled)
        end
      end)

    lease =
      try do
        caller_pid = caller.pid
        assert 1 = :erlang.trace(caller_pid, true, [:send, {:tracer, owner}])
        send(caller_pid, :run)
        assert_receive {:reserve_blocked, lease}, @event_timeout
        assert File.ls!(root) == []

        # Keep Admission blocked until the caller has taken the actual timeout path.
        assert_receive {:trace, ^caller_pid, :send,
                        {:"$gen_cast", {:cancel_register_workspace, ^caller_pid, ^lease}}, _},
                       @event_timeout

        assert File.ls!(root) == []
        lease
      after
        send(admission_pid, :unblock_reserve)
        :ok = :sys.remove(admission_pid, handler_id, @event_timeout)
      end

    assert {:ok, {:error, {:workspace, :timeout}}} = Task.yield(caller, @event_timeout)
    assert File.ls!(root) == []
    assert State.get_workspace(lease) == nil
  end

  @tag :tmp_dir
  @tag :capture_log
  test "Admission restart preserves failed close record while caller is active (W1, W6)",
       %{tmp_dir: root} do
    defmodule RestartFailCloseAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def close(_handle), do: {:error, :ebusy}
    end

    scratch = Path.join(root, "preserve-after-admission-restart")
    File.mkdir_p!(scratch)
    marker = Path.join(scratch, "still-owned.txt")
    File.write!(marker, "keep")

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.register_workspace(lease, scratch)

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)
    AB.Bench.State.put_handle(dead_worker, self(), lease, RestartFailCloseAdapter, :stuck)
    send(Process.whereis(AB.Bench.Watcher), :retry_cleanups)

    wait_for(
      fn ->
        AB.Bench.State.handle_count() == 0 and AB.Bench.State.workspace_close_failed?(lease)
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)
    Process.exit(old_admission, :kill)

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    _ = :sys.get_state(AB.Bench.Admission)
    assert AB.Bench.State.workspace_close_failed?(lease)
    assert {:error, :handle_close_failed} = AB.Bench.Watcher.await_lease_cleanups(lease, 2_000)

    assert :ok = Admission.release(lease)

    try do
      wait_for(
        fn -> match?({_, ^scratch, :retained, _}, AB.Bench.State.get_workspace(lease)) end,
        System.monotonic_time(:millisecond) + 2_000
      )

      assert File.exists?(marker)
    after
      send(Process.whereis(AB.Bench.Admission), :retry_retained)

      wait_for(
        fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
        System.monotonic_time(:millisecond) + 5_000
      )
    end
  end

  @tag :tmp_dir
  test "killed caller before mkdir succeeds never removes a pre-existing directory (W1)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    foreign = Path.join(root, "pre-existing-dir")
    File.mkdir_p!(foreign)
    sentinel = Path.join(foreign, "keep.txt")
    File.write!(sentinel, "foreign")

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease} = Admission.acquire(1_000)
        assert :ok = Admission.reserve_workspace(lease, foreign)
        send(owner, :reserved)
        await_release()
      end)

    assert_receive :reserved, 1_000
    Process.exit(caller.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, 1_000)
    wait_for(fn -> AB.Bench.State.workspace_count() == 0 end)
    _ = :sys.get_state(AB.Bench.Admission)

    assert File.read!(sentinel) == "foreign"

    owned = Path.join(root, "owned-dir")
    File.mkdir_p!(owned)

    caller2 =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease} = Admission.acquire(1_000)
        assert :ok = Admission.reserve_workspace(lease, owned)
        assert AB.Bench.State.activate_workspace(lease)
        send(owner, :activated)
        await_release()
      end)

    assert_receive :activated, 1_000
    Process.exit(caller2.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller2, 1_000)

    wait_for(
      fn -> not File.exists?(owned) and AB.Bench.State.workspace_count() == 0 end,
      System.monotonic_time(:millisecond) + 3_000
    )
  end

  test "handle existence and claim checks never copy large payloads off-task (W8)" do
    owner = self()
    start_owner_agent(owner)
    watcher_before = Process.whereis(AB.Bench.Watcher)
    handle_cleanups_before = Process.whereis(AB.Bench.HandleCleanups)

    defmodule LargeClaimAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close({:hold_slot, index}) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:slot_cleanup_started, index, self()})

        receive do
          :release_slot -> :ok
        after
          5_000 -> :ok
        end
      end

      def close(big_tuple) when is_tuple(big_tuple) do
        send(
          Agent.get(AB.Bench.WorkerTest.Owner, & &1),
          {:large_claim_closed, tuple_size(big_tuple)}
        )

        :ok
      end
    end

    big_handle = Tuple.duplicate(0, 8_500_000)
    probe_worker = self()
    AB.Bench.State.put_handle(probe_worker, self(), nil, LargeClaimAdapter, big_handle)

    try do
      assert :ok =
               Worker.run(
                 :prepare,
                 "small-heap-claim-check",
                 2_000,
                 fn ->
                   token = make_ref()
                   assert AB.Bench.State.has_handle?(probe_worker)
                   assert AB.Bench.State.claim_handle_start(probe_worker, token)
                   assert AB.Bench.State.handle_claim_matches?(probe_worker, token)
                   assert AB.Bench.State.cancel_handle_start(probe_worker, token)
                   :ok
                 end,
                 max_heap_words: 200_000
               )
    after
      AB.Bench.State.delete_handle(probe_worker)
    end

    slot_workers =
      for i <- 1..8 do
        pid = spawn(fn -> :ok end)
        wait_for(fn -> not Process.alive?(pid) end)
        AB.Bench.State.put_handle(pid, self(), nil, LargeClaimAdapter, {:hold_slot, i})
        pid
      end

    watcher = Process.whereis(AB.Bench.Watcher)
    send(watcher, :retry_cleanups)

    slot_tasks =
      for i <- 1..8 do
        assert_receive {:slot_cleanup_started, ^i, task_pid}, 5_000
        task_pid
      end

    slot_mons = Enum.map(slot_tasks, &{&1, Process.monitor(&1)})
    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)

    try do
      wait_for(fn -> map_size(:sys.get_state(watcher).cleanups) == 8 end)

      # All 8 Watcher cleanup slots are occupied, so await_cleanup/2 cannot start
      # dead_worker's cleanup and falls through to State.has_handle?(dead_worker).
      AB.Bench.State.put_handle(dead_worker, self(), nil, LargeClaimAdapter, big_handle)
      assert {:error, :handles_pending} = AB.Bench.Watcher.await_cleanup(dead_worker, 50)
      assert Process.whereis(AB.Bench.Watcher) == watcher_before
      assert Process.whereis(AB.Bench.HandleCleanups) == handle_cleanups_before
      assert {_, nil, 0, nil} = AB.Bench.State.get_handle_meta(dead_worker)

      Enum.each(slot_tasks, &send(&1, :release_slot))
      assert :ok = AB.Bench.Watcher.await_cleanup(dead_worker, 10_000)
      assert_received {:large_claim_closed, 8_500_000}
      assert Process.whereis(AB.Bench.Watcher) == watcher_before
      assert Process.whereis(AB.Bench.HandleCleanups) == handle_cleanups_before
    after
      Enum.each(slot_tasks, &send(&1, :release_slot))

      for {pid, mon} <- slot_mons do
        assert_receive {:DOWN, ^mon, :process, ^pid, _reason}, 5_000
      end

      for pid <- slot_workers, do: AB.Bench.State.delete_handle(pid)
      AB.Bench.State.delete_handle(dead_worker)
      wait_for(fn -> AB.Bench.State.handle_count() == 0 end)
      wait_for(fn -> DynamicSupervisor.count_children(AB.Bench.HandleCleanups).active == 0 end)
    end
  end

  test "full HandleCleanups pool defers a ninth handle without burning close attempts (W8)" do
    owner = self()
    start_owner_agent(owner)

    defmodule NinthCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:ninth_handle) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), :ninth_handle_closed)
        :ok
      end
    end

    blockers =
      for i <- 1..8 do
        Task.Supervisor.async_nolink(AB.Bench.HandleCleanups, fn ->
          send(owner, {:slot_busy, i, self()})
          await_release()
        end)
      end

    slot_pids =
      for i <- 1..8 do
        assert_receive {:slot_busy, ^i, pid}, 1_000
        pid
      end

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)
    AB.Bench.State.put_handle(dead_worker, self(), nil, NinthCloseAdapter, :ninth_handle)
    watcher = Process.whereis(AB.Bench.Watcher)

    try do
      for _ <- 1..15 do
        send(watcher, :retry_cleanups)

        wait_for(fn ->
          state = :sys.get_state(watcher)
          map_size(state.pending_starts) == 0 and map_size(state.cleanups) == 0
        end)
      end

      assert AB.Bench.State.has_handle?(dead_worker)
      assert {_, nil, 0, _} = AB.Bench.State.get_handle_meta(dead_worker)
      refute_received :ninth_handle_closed

      [first_pid | rest_pids] = slot_pids
      first_mon = Process.monitor(first_pid)
      send(first_pid, :release)
      assert_receive {:DOWN, ^first_mon, :process, ^first_pid, :normal}, 1_000
      wait_for(fn -> DynamicSupervisor.count_children(AB.Bench.HandleCleanups).active < 8 end)

      send(watcher, :retry_cleanups)
      assert :ok = AB.Bench.Watcher.await_cleanup(dead_worker, 5_000)
      assert_received :ninth_handle_closed
      assert AB.Bench.State.handle_count() == 0

      Enum.each(rest_pids, &send(&1, :release))
    after
      Enum.each(slot_pids, &send(&1, :release))
      Enum.each(blockers, &Task.yield(&1, 1_000))
      wait_for(fn -> DynamicSupervisor.count_children(AB.Bench.HandleCleanups).active == 0 end)
    end
  end

  @tag :tmp_dir
  @tag :capture_log
  test "Admission crash while release/1 is queued cleans up workspace for a live caller (W1)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    scratch = Path.join(root, "release-queued-during-crash")
    File.mkdir_p!(scratch)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease} = Admission.acquire(1_000)
        assert :ok = Admission.register_workspace(lease, scratch)
        send(owner, :workspace_registered)

        receive do
          :do_release ->
            assert :ok = Admission.release(lease)
            send(owner, :release_returned)
            await_release()
        after
          5_000 -> :timeout
        end
      end)

    assert_receive :workspace_registered, 1_000
    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)

    :ok = :sys.suspend(old_admission)

    try do
      send(caller.pid, :do_release)

      wait_for(fn ->
        case Process.info(old_admission, :message_queue_len) do
          {:message_queue_len, len} -> len >= 1
          nil -> false
        end
      end)

      Process.exit(old_admission, :kill)
    after
      try do
        if Process.alive?(old_admission), do: :sys.resume(old_admission)
      catch
        :exit, _ -> :ok
      end
    end

    assert_receive :release_returned, 2_000
    assert Process.alive?(caller.pid)

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    wait_for(
      fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
      System.monotonic_time(:millisecond) + 3_000
    )

    assert Process.alive?(caller.pid)
    send(caller.pid, :release)
    assert {:ok, :ok} = Task.yield(caller, 2_000)
  end

  test "Admission.acquire bounds mailbox under concurrent burst and timeout storm (W8)" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    admission_pid = Process.whereis(AB.Bench.Admission)
    :ok = :sys.suspend(admission_pid)

    try do
      tasks =
        for _ <- 1..64 do
          Task.Supervisor.async_nolink(supervisor, fn ->
            send(owner, {:ready, self()})

            receive do
              :go -> Admission.acquire(80)
            after
              2_000 -> {:error, :no_go}
            end
          end)
        end

      pids =
        for _ <- 1..64 do
          assert_receive {:ready, pid}, 1_000
          pid
        end

      Enum.each(pids, &send(&1, :go))

      results =
        Enum.map(tasks, fn task ->
          assert {:ok, result} = Task.yield(task, 2_000)
          result
        end)

      {:message_queue_len, burst_qlen} = Process.info(admission_pid, :message_queue_len)
      assert burst_qlen <= 32
      assert Enum.all?(results, &(&1 in [{:error, :timeout}, {:error, :overloaded}]))
      assert Enum.any?(results, &(&1 == {:error, :timeout}))
      assert Enum.count(results, &(&1 == {:error, :overloaded})) >= 32
    after
      :ok = :sys.resume(admission_pid)
    end

    wait_for(fn -> Process.info(admission_pid, :message_queue_len) == {:message_queue_len, 0} end)
    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease)

    :ok = :sys.suspend(admission_pid)

    try do
      for _ <- 1..31 do
        assert {:error, :timeout} = Admission.acquire(20)
      end

      assert {:error, :overloaded} = Admission.acquire(20)
      {:message_queue_len, storm_qlen} = Process.info(admission_pid, :message_queue_len)
      assert storm_qlen == 31
    after
      :ok = :sys.resume(admission_pid)
    end

    wait_for(fn -> Process.info(admission_pid, :message_queue_len) == {:message_queue_len, 0} end)
    assert {:ok, lease2} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease2)
  end

  @tag :tmp_dir
  test "linked helper started before index/1 returns an error exits on worker shutdown (W1, W6)",
       %{tmp_dir: root} do
    owner = self()
    start_owner_agent(owner)
    supervisor = start_supervised!(Task.Supervisor)

    defmodule LinkedErrorAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        target = Path.join(dir, "lib/walk.ex")
        parent = self()

        helper =
          spawn_link(fn ->
            {:ok, io} = File.open(target, [:read, :binary])
            send(parent, {:opened, self()})

            receive do
              :never -> File.close(io)
            after
              30_000 -> File.close(io)
            end
          end)

        receive do
          {:opened, ^helper} -> :ok
        after
          5_000 -> :ok
        end

        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:linked_helper, helper, self()})

        receive do
          :return_error -> {:error, :index_failed}
        after
          15_000 -> {:error, :index_failed}
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query(_index, _query), do: {:ok, []}
    end

    fixture = Enum.find(AB.Bench.Fixtures.accuracy(), &(&1.name == "elixir"))
    fixture_root = Path.join(root, "elixir")

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Worker.run(:accuracy, "linked-error", 15_000, fn ->
          AB.Bench.Accuracy.run(LinkedErrorAdapter, fixture_root, fixture)
        end)
      end)

    assert_receive {:linked_helper, helper_pid, worker_pid}, 5_000
    helper_mon = Process.monitor(helper_pid)
    send(worker_pid, :return_error)

    assert {:ok, %{status: :failed, error: %{kind: :adapter_error, callback: :index}}} =
             Task.yield(caller, 5_000)

    assert_receive {:DOWN, ^helper_mon, :process, ^helper_pid, :shutdown}, 5_000
    assert :ok = AB.Bench.Workspace.remove(fixture_root)
    refute File.exists?(fixture_root)
  end

  test "await_lease_cleanups fails closed when Watcher is suspended while a handleless worker runs (W1)" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        {:ok, lease} = Admission.acquire(1_000)
        send(owner, {:writer_lease, lease})

        try do
          Worker.run(
            :prepare,
            "handleless-writer",
            5_000,
            fn ->
              send(owner, {:writer_started, self()})
              await_release()
            end,
            lease: lease
          )
        after
          Admission.release(lease)
        end
      end)

    assert_receive {:writer_lease, lease}, 1_000
    assert_receive {:writer_started, writer_pid}, 1_000
    writer_mon = Process.monitor(writer_pid)
    watcher_pid = Process.whereis(AB.Bench.Watcher)
    :ok = :sys.suspend(watcher_pid)

    try do
      assert {:error, :handles_pending} = AB.Bench.Watcher.await_lease_cleanups(lease, 100)
      assert Process.alive?(writer_pid)
    after
      :ok = :sys.resume(watcher_pid)
    end

    assert :ok = AB.Bench.Watcher.await_lease_cleanups(lease, 2_000)
    assert_receive {:DOWN, ^writer_mon, :process, ^writer_pid, :killed}, 1_000
    assert {:ok, {:error, _}} = Task.yield(caller, 2_000)
  end

  @tag :tmp_dir
  test "killed acquiring callers reclaim admission slots without exhausting Admission (W1, W8)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    admission_pid = Process.whereis(AB.Bench.Admission)

    holders =
      for i <- 1..31 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          assert {:ok, slot} = AB.Bench.State.claim_slot(:admission, admission_pid, 31)
          send(owner, {:slot_claimed, i, slot, self()})
          await_release()
        end)
      end

    holder_pids =
      for i <- 1..31 do
        assert_receive {:slot_claimed, ^i, _slot, pid}, 1_000
        pid
      end

    # All 31 in-flight acquire slots are occupied by live callers.
    assert {:error, :overloaded} = Admission.acquire(100)
    assert {:error, :overloaded} = AB.Bench.run(tmp_dir: Path.join(root, "missing"))

    # Hard-kill every slot holder so none run an after block or release_slot/4.
    Enum.each(holder_pids, &Process.exit(&1, :kill))

    for holder <- holders do
      assert {:exit, :killed} = Task.yield(holder, 1_000)
    end

    wait_for(fn -> Enum.all?(holder_pids, &(not Process.alive?(&1))) end)

    # Next acquire reclaims dead caller slots instead of returning :overloaded forever.
    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease)
    assert AB.Bench.State.slot_count(:admission) == 0
    assert {:error, {:workspace, :enoent}} = AB.Bench.run(tmp_dir: Path.join(root, "missing"))
  end

  @tag :tmp_dir
  test "creation worker kill after mkdir cleans created dir and keeps existing dirs (W1)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    # Creation worker killed after File.mkdir succeeds and before activate_workspace/1.
    created = Path.join(root, "killed-after-mkdir")
    assert {:ok, lease} = Admission.acquire(@event_timeout)

    try do
      assert :ok = Admission.reserve_workspace(lease, created, @event_timeout)

      mkdir_then_kill = fn path ->
        :ok = File.mkdir(path)
        send(owner, {:mkdir_created, path})
        Process.exit(self(), :kill)
      end

      assert {:error, :worker_killed} =
               AB.Bench.create_registered_workspace(created, lease, mkdir: mkdir_then_kill)

      assert_received {:mkdir_created, ^created}
      wait_workspace_removed(lease, created)
    after
      Admission.release(lease)
    end

    # Caller and creation worker both killed after mkdir succeeds.
    created2 = Path.join(root, "caller-killed-after-mkdir")

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        assert {:ok, lease2} = Admission.acquire(@event_timeout)
        assert :ok = Admission.reserve_workspace(lease2, created2, @event_timeout)

        # Hold the creating state under a supervised worker with time for the kill handshake.
        Worker.run(
          :workspace,
          :create,
          @event_timeout,
          fn ->
            assert State.begin_workspace_create(lease2)
            assert {:ok, ^created2} = Workspace.create_at(created2)
            send(owner, {:mkdir_created2, lease2, self()})

            receive do
              :release -> :ok
            after
              @event_timeout -> exit(:caller_not_killed)
            end
          end,
          lease: lease2
        )
      end)

    assert_receive {:mkdir_created2, lease2, worker_pid}, @event_timeout
    worker_mon = Process.monitor(worker_pid)
    assert File.dir?(created2)
    Process.exit(caller.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, @event_timeout)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, @event_timeout

    wait_workspace_removed(lease2, created2)

    # Pre-existing empty directory is never removed on :eexist.
    preexisting_empty = Path.join(root, "pre-existing-empty")
    File.mkdir_p!(preexisting_empty)
    assert {:ok, lease3} = Admission.acquire(@event_timeout)

    try do
      assert :ok = Admission.reserve_workspace(lease3, preexisting_empty, @event_timeout)
      assert {:error, :eexist} = AB.Bench.create_registered_workspace(preexisting_empty, lease3)
      assert File.dir?(preexisting_empty)
      assert State.get_workspace(lease3) == nil
    after
      Admission.release(lease3)
    end
  end

  @tag :tmp_dir
  @tag :capture_log
  test "surviving cleanup task preserves close-failed workspace across Admission restart (W1)",
       %{tmp_dir: root} do
    owner = self()
    start_owner_agent(owner)

    defmodule SurvivingTaskFailAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:fail), do: {:error, :ebusy}

      def close(:hold) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:hold_close_started, self()})

        receive do
          :finish_hold_close -> :ok
        after
          5_000 -> :ok
        end
      end
    end

    scratch = Path.join(root, "surviving-task-preserve")
    File.mkdir_p!(scratch)
    marker = Path.join(scratch, "still-owned.txt")
    File.write!(marker, "adapter-owned")

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.register_workspace(lease, scratch)

    dead_fail = spawn(fn -> :ok end)
    dead_hold = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_fail) and not Process.alive?(dead_hold) end)

    AB.Bench.State.put_handle(dead_hold, self(), lease, SurvivingTaskFailAdapter, :hold)
    watcher = Process.whereis(AB.Bench.Watcher)
    send(watcher, :retry_cleanups)
    assert_receive {:hold_close_started, hold_close_pid}, 5_000

    # Release lease while dead_hold keeps Watcher from replying so the cleanup
    # task enters Watcher.lease_waiters before dead_fail exhausts retries.
    assert :ok = Admission.release(lease)

    wait_for(
      fn -> Map.has_key?(:sys.get_state(watcher).lease_waiters, lease) end,
      System.monotonic_time(:millisecond) + 3_000
    )

    AB.Bench.State.put_handle(dead_fail, self(), lease, SurvivingTaskFailAdapter, :fail)
    for _ <- 1..11, do: AB.Bench.State.bump_handle_attempts(dead_fail)
    send(watcher, :retry_cleanups)

    wait_for(
      fn ->
        not AB.Bench.State.has_handle?(dead_fail) and
          AB.Bench.State.workspace_close_failed?(lease)
      end,
      System.monotonic_time(:millisecond) + 5_000
    )

    assert {_, ^scratch, :handle_close_failed_released, _} = AB.Bench.State.get_workspace(lease)
    assert DynamicSupervisor.count_children(AB.Bench.Cleanups).active >= 1

    old_admission = Process.whereis(AB.Bench.Admission)
    old_watcher = Process.whereis(AB.Bench.Watcher)
    old_workers = Process.whereis(AB.Bench.Workers)

    # Suspend Watcher so finishing dead_hold deletes the last handle before
    # Watcher can reply to the surviving cleanup task.
    :ok = :sys.suspend(old_watcher)

    try do
      send(hold_close_pid, :finish_hold_close)
      wait_for(fn -> AB.Bench.State.handle_count() == 0 end)
      Process.exit(old_admission, :kill)
      Process.exit(old_watcher, :kill)
    after
      try do
        if Process.alive?(old_watcher), do: :sys.resume(old_watcher)
      catch
        :exit, _ -> :ok
      end
    end

    wait_restarted(%{
      AB.Bench.Admission => old_admission,
      AB.Bench.Watcher => old_watcher,
      AB.Bench.Workers => old_workers
    })

    try do
      wait_for(
        fn ->
          match?({_, ^scratch, :retained, _}, AB.Bench.State.get_workspace(lease)) and
            DynamicSupervisor.count_children(AB.Bench.Cleanups).active == 0
        end,
        System.monotonic_time(:millisecond) + 5_000
      )

      assert File.read!(marker) == "adapter-owned"
    after
      send(Process.whereis(AB.Bench.Admission), :retry_retained)

      wait_for(
        fn -> not File.exists?(scratch) and AB.Bench.State.workspace_count() == 0 end,
        System.monotonic_time(:millisecond) + 5_000
      )
    end
  end

  @tag :tmp_dir
  test "bounds AB.Bench.Workers mailbox under repeated starts and concurrent bursts (W8)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    workers_pid = Process.whereis(AB.Bench.Workers)
    :ok = :sys.suspend(workers_pid)

    try do
      for _ <- 1..16 do
        assert {:error, :timeout} =
                 Worker.run(:accuracy, "worker-storm", 20, fn ->
                   send(owner, :storm_worker_ran)
                   :ok
                 end)
      end

      assert {:error, :overloaded} = Worker.run(:accuracy, "worker-cap", 20, fn -> :ok end)
      assert {:error, {:workspace, :overloaded}} = AB.Bench.run(tmp_dir: root)
      assert {:error, {:workspace, :overloaded}} = AB.Bench.run(tmp_dir: root)

      {:message_queue_len, storm_qlen} = Process.info(workers_pid, :message_queue_len)
      assert storm_qlen == 16
      assert File.ls!(root) == []
    after
      :ok = :sys.resume(workers_pid)
    end

    wait_for(fn -> Process.info(workers_pid, :message_queue_len) == {:message_queue_len, 0} end)
    assert :ok = Worker.run(:accuracy, "after-worker-storm", 1_000, fn -> :ok end)
    refute_received :storm_worker_ran

    :ok = :sys.suspend(workers_pid)

    try do
      tasks =
        for _ <- 1..32 do
          Task.Supervisor.async_nolink(supervisor, fn ->
            send(owner, {:worker_burst_ready, self()})

            receive do
              :go -> Worker.run(:accuracy, "worker-burst", 80, fn -> :ok end)
            after
              2_000 -> {:error, :no_go}
            end
          end)
        end

      pids =
        for _ <- 1..32 do
          assert_receive {:worker_burst_ready, pid}, 1_000
          pid
        end

      Enum.each(pids, &send(&1, :go))

      results =
        Enum.map(tasks, fn task ->
          assert {:ok, result} = Task.yield(task, 2_000)
          result
        end)

      {:message_queue_len, burst_qlen} = Process.info(workers_pid, :message_queue_len)
      assert burst_qlen <= 16
      assert Enum.all?(results, &(&1 in [{:error, :timeout}, {:error, :overloaded}]))
      assert Enum.any?(results, &(&1 == {:error, :timeout}))
      assert Enum.count(results, &(&1 == {:error, :overloaded})) >= 16
    after
      :ok = :sys.resume(workers_pid)
    end

    wait_for(fn -> Process.info(workers_pid, :message_queue_len) == {:message_queue_len, 0} end)
    assert :ok = Worker.run(:accuracy, "after-worker-burst", 1_000, fn -> :ok end)
    assert AB.Bench.State.slot_count(AB.Bench.Workers) == 0
  end

  @tag :tmp_dir
  @tag timeout: 30_000
  test "waiting on recoverable handle close does not consume workspace retry attempts (W1, W6)",
       %{tmp_dir: root} do
    owner = self()
    start_owner_agent(owner)
    close_attempts = :counters.new(1, [])

    defmodule SlowRecoverableCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(counter) do
        :counters.add(counter, 1, 1)
        attempt = :counters.get(counter, 1)
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), {:recoverable_close, attempt, self()})

        if attempt == 1 do
          # Hold past Watcher's 4s handle_close_timeout so attempt 1 times out.
          receive do
            :never -> {:error, :ebusy}
          after
            10_000 -> {:error, :ebusy}
          end
        else
          receive do
            :finish_recoverable_close -> :ok
          after
            10_000 -> :ok
          end
        end
      end
    end

    scratch = Path.join(root, "recoverable-handle-workspace")
    File.mkdir_p!(scratch)

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.register_workspace(lease, scratch)

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)

    AB.Bench.State.put_handle(
      dead_worker,
      self(),
      lease,
      SlowRecoverableCloseAdapter,
      close_attempts
    )

    admission = Process.whereis(AB.Bench.Admission)
    assert :ok = Admission.release(lease)

    wait_for(fn -> Map.has_key?(:sys.get_state(admission).cleanups, lease) end)
    %{token: task1_token} = Map.fetch!(:sys.get_state(admission).cleanups, lease)

    # Attempt 1 times out at 4s and attempt 2 starts at ~4.1s.
    assert_receive {:recoverable_close, 1, _pid1}, 5_000
    assert_receive {:recoverable_close, 2, pid2}, 6_000

    # Wait until Admission's first workspace cleanup task exits after its 5s
    # await_lease_cleanups window (:handles_pending).
    wait_for(
      fn ->
        case Map.get(:sys.get_state(admission).cleanups, lease) do
          %{token: ^task1_token} -> false
          _ -> true
        end
      end,
      System.monotonic_time(:millisecond) + 4_000
    )

    assert {_, ^scratch, :pending_cleanup, 0} = AB.Bench.State.get_workspace(lease)
    assert File.dir?(scratch)

    # Once the handle closes on attempt 2, Admission removes the workspace.
    send(pid2, :finish_recoverable_close)

    wait_for(
      fn ->
        not File.exists?(scratch) and
          AB.Bench.State.handle_count() == 0 and
          AB.Bench.State.workspace_count() == 0
      end,
      System.monotonic_time(:millisecond) + 5_000
    )
  end

  test "slow handle close does not turn a pre-deadline worker kill into a timeout (W1)" do
    owner = self()
    start_owner_agent(owner)

    defmodule SlowCloseAfterKillAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:slow_after_kill) do
        receive do
          :never -> :ok
        after
          200 ->
            send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), :slow_after_kill_closed)
            :ok
        end
      end
    end

    assert {:error, :worker_killed} =
             Worker.run(:accuracy, "kill-before-slow-close", 100, fn ->
               AB.Bench.Watcher.set_handle(SlowCloseAfterKillAdapter, :slow_after_kill)
               Process.exit(self(), :kill)
             end)

    assert_received :slow_after_kill_closed
    wait_for(fn -> AB.Bench.State.handle_count() == 0 end)
  end

  @tag :capture_log
  test "busy HandleCleanups defers closes and ignores stale retry tokens (W8)" do
    owner = self()
    start_owner_agent(owner)
    handle_cleanups_pid = Process.whereis(AB.Bench.HandleCleanups)
    watcher = Process.whereis(AB.Bench.Watcher)

    defmodule BusyQueueCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:busy_queue_handle) do
        send(Agent.get(AB.Bench.WorkerTest.Owner, & &1), :busy_queue_handle_closed)
        :ok
      end
    end

    dead_worker = spawn(fn -> :ok end)
    wait_for(fn -> not Process.alive?(dead_worker) end)

    :ok = :sys.suspend(handle_cleanups_pid)

    try do
      for i <- 1..16, do: send(handle_cleanups_pid, {:flood, i})

      assert {:error, :busy} =
               AB.Bench.State.send_cleanup_request(
                 :adapter_handle,
                 1_000,
                 fn -> :ok end,
                 pool: AB.Bench.HandleCleanups
               )

      AB.Bench.State.put_handle(
        dead_worker,
        self(),
        nil,
        BusyQueueCloseAdapter,
        :busy_queue_handle
      )

      for _ <- 1..15 do
        send(watcher, :retry_cleanups)
        _ = :sys.get_state(watcher)
      end

      assert AB.Bench.State.has_handle?(dead_worker)
      assert {_, nil, 0, nil} = AB.Bench.State.get_handle_meta(dead_worker)
      assert {:message_queue_len, 16} = Process.info(handle_cleanups_pid, :message_queue_len)

      # Check a snapshot because the live timer can re-arm between sys calls.
      state = :sys.get_state(watcher, 1_000)
      assert is_reference(state.retry_timer)
      assert is_reference(state.retry_token)

      assert {:noreply, ^state} =
               AB.Bench.Watcher.handle_info({:retry_cleanups, make_ref()}, state)

      refute_received :busy_queue_handle_closed
    after
      :ok = :sys.resume(handle_cleanups_pid)
    end

    # The armed retry timer fires on its own after resume and closes the handle.
    assert_receive :busy_queue_handle_closed, 5_000
    assert :ok = AB.Bench.Watcher.await_cleanup(dead_worker, 5_000)
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :tmp_dir
  @tag timeout: 60_000
  test "Admission caps cleanup backlog and admits again once drained (W8)", %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    admission = Process.whereis(AB.Bench.Admission)
    init = fn -> %{owner: owner, released: false, close_pids: []} end

    start_supervised!(%{
      id: AB.Bench.WorkerTest.BacklogControl,
      start: {Agent, :start_link, [init, [name: AB.Bench.WorkerTest.BacklogControl]]}
    })

    defmodule BacklogCloseAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(_root), do: {:ok, {:backlog_handle, make_ref()}}

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query(_index, _query), do: {:ok, []}

      @impl true
      def close({:backlog_handle, ref}) do
        if Process.whereis(AB.Bench.WorkerTest.BacklogControl) do
          close_pid = self()

          {wait?, target} =
            Agent.get_and_update(AB.Bench.WorkerTest.BacklogControl, fn state ->
              if state.released do
                {{false, state.owner}, state}
              else
                {{true, state.owner}, %{state | close_pids: [close_pid | state.close_pids]}}
              end
            end)

          if wait? do
            send(target, {:backlog_close_started, ref, close_pid})

            receive do
              :finish_close -> :ok
            after
              30_000 -> :ok
            end
          else
            :ok
          end
        else
          :ok
        end
      end
    end

    try do
      for i <- 1..8 do
        ref = make_ref()
        scratch = Path.join(root, "backlog-#{i}")
        File.mkdir_p!(scratch)

        caller =
          Task.Supervisor.async_nolink(supervisor, fn ->
            {:ok, lease} = Admission.acquire(5_000)
            :ok = Admission.register_workspace(lease, scratch)

            Worker.run(
              :accuracy,
              "backlog-#{i}",
              60_000,
              fn ->
                AB.Bench.Watcher.set_handle(BacklogCloseAdapter, {:backlog_handle, ref})
                send(owner, {:backlog_worker_ready, ref, self()})

                receive do
                  {:confirm_monitor, ^ref} ->
                    send(owner, {:backlog_worker_monitored, ref})
                    await_release()
                after
                  10_000 -> :monitor_missing
                end
              end,
              lease: lease
            )
          end)

        assert_receive {:backlog_worker_ready, ^ref, worker_pid}, 10_000
        worker_mon = Process.monitor(worker_pid)
        send(worker_pid, {:confirm_monitor, ref})
        assert_receive {:backlog_worker_monitored, ^ref}, 5_000
        Process.exit(caller.pid, :kill)
        assert {:exit, :killed} = Task.yield(caller, 10_000)
        assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 10_000
        assert_receive {:backlog_close_started, ^ref, close_pid}, 10_000

        assert close_pid in Agent.get(AB.Bench.WorkerTest.BacklogControl, & &1.close_pids)

        wait_for(
          fn ->
            :sys.get_state(admission).holder == nil and
              AB.Bench.State.handle_count() == i and
              AB.Bench.State.workspace_count() == i
          end,
          System.monotonic_time(:millisecond) + 10_000
        )
      end

      assert length(File.ls!(root)) == 8

      assert {:error, :cleanup_backlog} =
               AB.Bench.run(tmp_dir: root, adapter: BacklogCloseAdapter)

      assert {:error, :cleanup_backlog} = Admission.acquire(1_000)
      assert length(File.ls!(root)) == 8
      assert AB.Bench.State.handle_count() == 8
      assert AB.Bench.State.workspace_count() == 8
    after
      close_pids =
        Agent.get_and_update(AB.Bench.WorkerTest.BacklogControl, fn state ->
          {state.close_pids, %{state | released: true, close_pids: []}}
        end)

      Enum.each(close_pids, &send(&1, :finish_close))

      wait_for(
        fn ->
          AB.Bench.State.handle_count() == 0 and
            AB.Bench.State.workspace_count() == 0 and
            DynamicSupervisor.count_children(AB.Bench.Cleanups).active == 0 and
            DynamicSupervisor.count_children(AB.Bench.HandleCleanups).active == 0 and
            File.ls!(root) == []
        end,
        System.monotonic_time(:millisecond) + 10_000
      )
    end

    assert {:ok, lease} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease)
  end

  @tag :tmp_dir
  test "Admission enforces handle and workspace caps without copying payloads (W8)",
       %{tmp_dir: root} do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    admission_before = Process.whereis(AB.Bench.Admission)

    wait_for(fn -> AB.Bench.State.workspace_count() == 0 end)

    defmodule CapProbeAdapter do
      @behaviour AB.Bench.Adapter
      @impl true
      def close(_handle), do: :ok
    end

    holders =
      for i <- 1..8 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(owner, {:cap_holder, i, self()})
          await_release()
        end)
      end

    holder_pids =
      for i <- 1..8 do
        assert_receive {:cap_holder, ^i, pid}, 1_000
        pid
      end

    try do
      big_handle = Tuple.duplicate(0, 8_500_000)

      holder_pids
      |> Enum.with_index(1)
      |> Enum.each(fn {pid, idx} ->
        handle = if idx == 8, do: big_handle, else: {:small, idx}
        AB.Bench.State.put_handle(pid, self(), nil, CapProbeAdapter, handle)
      end)

      assert AB.Bench.State.handle_count() == 8
      assert AB.Bench.State.workspace_count() == 0
      assert {:error, :cleanup_backlog} = Admission.acquire(1_000)
      assert Process.whereis(AB.Bench.Admission) == admission_before

      assert {:error, :cleanup_backlog} =
               Worker.run(
                 :prepare,
                 "small-heap-backlog-check",
                 2_000,
                 fn -> Admission.acquire(1_000) end,
                 max_heap_words: 200_000
               )

      AB.Bench.State.delete_handle(hd(holder_pids))
      assert AB.Bench.State.handle_count() == 7
      assert {:ok, lease} = Admission.acquire(1_000)
      assert :ok = Admission.release(lease)
    after
      Enum.each(holder_pids, &AB.Bench.State.delete_handle/1)
      Enum.each(holder_pids, &send(&1, :release))
      Enum.each(holders, &Task.yield(&1, 1_000))
      wait_for(fn -> AB.Bench.State.handle_count() == 0 end)
    end

    blockers =
      for i <- 1..8 do
        Task.Supervisor.async_nolink(AB.Bench.Cleanups, fn ->
          send(owner, {:cleanup_blocker, i, self()})
          await_release()
        end)
      end

    blocker_pids =
      for i <- 1..8 do
        assert_receive {:cleanup_blocker, ^i, pid}, 1_000
        pid
      end

    try do
      for i <- 1..8 do
        scratch = Path.join(root, "pending-cap-#{i}")
        File.mkdir_p!(scratch)
        assert {:ok, lease} = Admission.acquire(1_000)
        assert :ok = Admission.register_workspace(lease, scratch)
        assert :ok = Admission.release(lease)
      end

      assert AB.Bench.State.handle_count() == 0
      assert AB.Bench.State.workspace_count() == 8
      assert {:error, :cleanup_backlog} = Admission.acquire(1_000)
      assert {:error, :cleanup_backlog} = AB.Bench.run(tmp_dir: root)
    after
      Enum.each(blocker_pids, &send(&1, :release))
      Enum.each(blockers, &Task.yield(&1, 1_000))

      wait_for(
        fn ->
          AB.Bench.State.workspace_count() == 0 and
            DynamicSupervisor.count_children(AB.Bench.Cleanups).active == 0 and
            File.ls!(root) == []
        end,
        System.monotonic_time(:millisecond) + 5_000
      )
    end

    assert {:ok, lease2} = Admission.acquire(1_000)
    assert :ok = Admission.release(lease2)
  end

  @tag :tmp_dir
  @tag timeout: 60_000
  test "retained close-failed workspaces cap admission and drain via real timer (W8)",
       %{tmp_dir: root} do
    defmodule EbusyRetainAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def close(:ebusy_retain), do: {:error, :ebusy}
    end

    owner = self()
    admission = Process.whereis(AB.Bench.Admission)
    Application.put_env(:ab_bench, :retained_initial_backoff_ms, 150)
    Application.put_env(:ab_bench, :retained_max_backoff_ms, 300)

    try do
      blockers =
        for _ <- 1..8 do
          Task.Supervisor.async_nolink(AB.Bench.Cleanups, fn ->
            send(owner, {:retained_blocker_ready, self()})
            await_release()
          end)
        end

      try do
        for %{pid: pid} <- blockers do
          assert_receive {:retained_blocker_ready, ^pid}, 1_000
        end

        leases =
          for i <- 1..8 do
            scratch = Path.join(root, "retained-cap-#{i}")
            File.mkdir_p!(scratch)
            assert {:ok, lease} = Admission.acquire(1_000)

            try do
              assert :ok = Admission.register_workspace(lease, scratch)

              {dead_worker, monitor} = spawn_monitor(fn -> :ok end)
              assert_receive {:DOWN, ^monitor, :process, ^dead_worker, :normal}, 1_000

              AB.Bench.State.put_handle(
                dead_worker,
                self(),
                lease,
                EbusyRetainAdapter,
                :ebusy_retain
              )

              for _ <- 1..11, do: AB.Bench.State.bump_handle_attempts(dead_worker)

              assert {:error, :handle_close_failed} =
                       AB.Bench.Watcher.await_lease_cleanups(lease, 5_000)
            after
              :ok = Admission.release(lease)
            end

            assert {_, ^scratch, :retained, _} = AB.Bench.State.get_workspace(lease)
            lease
          end

        assert AB.Bench.State.handle_count() == 0
        assert AB.Bench.State.workspace_count() == 8
        assert length(File.ls!(root)) == 8

        assert {:error, :cleanup_backlog} = AB.Bench.run(tmp_dir: root)
        assert {:error, :cleanup_backlog} = Admission.acquire(1_000)

        # With all cleanup slots occupied, a timer retry has to defer the lease.
        [first_lease | _] = leases
        %{retained_due: due} = :sys.get_state(admission, 1_000)
        first_due = Map.fetch!(due, first_lease)

        wait_for(
          fn ->
            %{retained_due: due} = :sys.get_state(admission, 1_000)
            Map.fetch!(due, first_lease) > first_due
          end,
          System.monotonic_time(:millisecond) + 5_000
        )

        assert AB.Bench.State.workspace_count() == 8
        assert length(File.ls!(root)) == 8
      after
        Enum.each(blockers, &send(&1.pid, :release))
      end

      for blocker <- blockers do
        assert {:ok, :ok} = Task.yield(blocker, 1_000)
      end

      # The real timer must drain the retained leases once cleanup slots are free.
      wait_for(
        fn -> AB.Bench.State.workspace_count() == 0 and File.ls!(root) == [] end,
        System.monotonic_time(:millisecond) + 10_000
      )

      assert {:ok, lease_after} = Admission.acquire(1_000)
      assert :ok = Admission.release(lease_after)
    after
      Application.delete_env(:ab_bench, :retained_initial_backoff_ms)
      Application.delete_env(:ab_bench, :retained_max_backoff_ms)
    end
  end

  @tag :tmp_dir
  @tag timeout: 60_000
  test "retained workspace removal frees adapter scratch files after close fails (W6, W8)",
       %{tmp_dir: root} do
    defmodule WorkspaceScratchEbusyAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if Path.basename(dir) == "elixir" do
          scratch_dir = Path.join(dir, ".ab_bench_index")
          File.mkdir_p!(scratch_dir)
          File.write!(Path.join(scratch_dir, "index.bin"), "cached-index-bytes")
          {:ok, :scratch_ebusy}
        else
          {:error, :skip}
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query(_index, _query), do: {:ok, []}

      @impl true
      def close(:scratch_ebusy), do: {:error, :ebusy}
    end

    cleanups_pid = Process.whereis(AB.Bench.Cleanups)
    Application.put_env(:ab_bench, :retained_initial_backoff_ms, 100)
    Application.put_env(:ab_bench, :retained_max_backoff_ms, 200)

    try do
      :ok = :sys.suspend(cleanups_pid)

      {lease, scratch, scratch_file} =
        try do
          assert {:ok, report} =
                   AB.Bench.run(tmp_dir: root, adapter: WorkspaceScratchEbusyAdapter)

          assert report.cleanup == %{status: :failed, error: :handle_close_failed}
          assert AB.Bench.State.handle_count() == 0
          assert [dir] = File.ls!(root)
          scratch = Path.join(root, dir)
          assert [{lease, _, ^scratch, :retained, _}] = State.list_retained_workspaces()
          file = Path.join([scratch, "elixir", ".ab_bench_index", "index.bin"])
          assert File.read!(file) == "cached-index-bytes"
          {lease, scratch, file}
        after
          :ok = :sys.resume(cleanups_pid)
        end

      wait_workspace_removed(lease, scratch)

      refute File.exists?(scratch_file)
      assert File.ls!(root) == []
    after
      Application.delete_env(:ab_bench, :retained_initial_backoff_ms)
      Application.delete_env(:ab_bench, :retained_max_backoff_ms)
    end
  end

  def capture_event([:ab, :bench, :stage], measurements, meta, pid) do
    send(pid, {:stage, measurements, meta})
  end

  def capture_event([:ab, :bench, :run], measurements, meta, pid) do
    send(pid, {:run, measurements, meta})
  end

  defp start_owner_agent(owner) do
    start_supervised!(%{
      id: AB.Bench.WorkerTest.Owner,
      start: {Agent, :start_link, [fn -> owner end, [name: AB.Bench.WorkerTest.Owner]]}
    })
  end

  defp wait_restarted(before_pids) do
    wait_for(fn ->
      Enum.all?(before_pids, fn {name, old_pid} ->
        pid = Process.whereis(name)
        is_pid(pid) and pid != old_pid and Process.alive?(pid)
      end)
    end)
  end

  defp wait_workspace_removed(lease, path) do
    wait_for(fn ->
      State.get_workspace(lease) == nil and File.lstat(path) == {:error, :enoent}
    end)
  end

  defp wait_for(predicate, deadline \\ System.monotonic_time(:millisecond) + @event_timeout) do
    unless predicate.() do
      assert System.monotonic_time(:millisecond) < deadline
      :erlang.yield()
      wait_for(predicate, deadline)
    end
  end

  defp await_release do
    receive do
      :release -> :ok
    after
      10_000 -> :release_missing
    end
  end
end
