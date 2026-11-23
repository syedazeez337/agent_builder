defmodule AB.Graph.RunnerTest do
  use ExUnit.Case, async: true

  # Crash and heap-kill tests log expected worker failures.
  @moduletag :capture_log

  alias AB.Graph
  alias AB.Graph.Layout.Result
  alias AB.Graph.Runner
  alias AB.Graph.Telemetry

  defp start_runner(opts \\ []) do
    id = make_ref()
    ts_name = {:via, Registry, {AB.Graph.Registry, {:ts, id}}}
    ts_pid = start_supervised!({Task.Supervisor, name: ts_name}, id: {:ts, id})
    starter_name = {:via, Registry, {AB.Graph.Registry, {:starter, id}}}
    starter_pid = start_supervised!({Task.Supervisor, name: starter_name}, id: {:starter, id})
    runner_name = Runner.via(id)

    full_opts =
      Keyword.merge(
        [
          name: runner_name,
          task_supervisor: ts_name,
          starter_supervisor: starter_name,
          max_concurrency: 2,
          default_timeout: 2_000
        ],
        opts
      )

    pid = start_supervised!({Runner, full_opts}, id: {:runner, id})

    %{
      runner: runner_name,
      pid: pid,
      ts: ts_name,
      ts_pid: ts_pid,
      starter_pid: starter_pid,
      id: id
    }
  end

  defp telemetry_hook do
    test_pid = self()
    fn event, meas, meta -> send(test_pid, {:telemetry, event, meas, meta}) end
  end

  defp active(runner) do
    {:ok, %{active: n}} = Runner.status(runner)
    n
  end

  # Polls the runner's own bookkeeping (a synchronous call, never a sleep) until the
  # permit count converges, because worker `:DOWN` delivery to the runner is async.
  defp await_active(runner, expected, deadline_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    do_await_active(runner, expected, deadline)
  end

  defp do_await_active(runner, expected, deadline) do
    case Runner.status(runner) do
      {:ok, %{active: ^expected}} ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) < deadline do
          :erlang.yield()
          do_await_active(runner, expected, deadline)
        else
          flunk("runner never reached #{expected} active permits, last: #{inspect(other)}")
        end
    end
  end

  defp blocking_job(test_pid, tag) do
    fn ->
      send(test_pid, {tag, self()})

      receive do
        :release -> {:ok, :done}
      after
        6_000 -> {:error, :unreleased}
      end
    end
  end

  test "runs layouts and SVG renders through the supervised boundary with telemetry" do
    %{runner: runner} = start_runner(on_telemetry: telemetry_hook())

    {:ok, g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
    assert {:ok, res} = Runner.layout(g, :layered, runner: runner)
    assert length(res.nodes) == 2

    assert_receive {:telemetry, [:ab_graph, :layout, :start], %{system_time: _},
                    %{operation: :layout, engine: :layered}},
                   1_000

    assert_receive {:telemetry, [:ab_graph, :layout, :stop], %{duration_ms: _},
                    %{operation: :layout, status: :ok}},
                   1_000

    assert {:ok, svg} = Runner.render_svg(g, :layered, runner: runner)
    assert String.starts_with?(svg, "<svg ")
    assert {:ok, svg2} = Runner.to_svg(res, runner: runner)
    assert String.starts_with?(svg2, "<svg ")
    assert active(runner) == 0
  end

  test "enforces bounded concurrency (W8) and sheds excess callers with :overloaded" do
    %{runner: runner} = start_runner(max_concurrency: 1, on_telemetry: telemetry_hook())
    test_pid = self()

    blocker =
      Task.async(fn ->
        Runner.run(runner, %{operation: :layout, engine: :layered}, blocking_job(test_pid, :w),
          timeout: 5_000
        )
      end)

    assert_receive {:w, worker_pid}, 1_000
    assert {:ok, %{active: 1, max_concurrency: 1}} = Runner.status(runner)

    {:ok, g} = Graph.from_spec(nodes: ["a"])
    assert {:error, :overloaded} = Runner.layout(g, :layered, runner: runner)

    assert_receive {:telemetry, [:ab_graph, :layout, :rejected], %{active: 1},
                    %{reason: :overloaded}},
                   1_000

    send(worker_pid, :release)
    assert {:ok, :done} = Task.await(blocker, 2_000)
    await_active(runner, 0)
  end

  test "enforces explicit deadlines and terminates hung workers" do
    %{runner: runner} = start_runner(default_timeout: 50, on_telemetry: telemetry_hook())
    test_pid = self()

    result =
      Runner.run(
        runner,
        %{operation: :layout, engine: :force},
        fn ->
          send(test_pid, {:hung_worker, self()})

          receive do
            :never -> {:ok, :impossible}
          end
        end,
        timeout: 40
      )

    assert result == {:error, :timeout}
    assert_receive {:hung_worker, worker_pid}, 1_000
    ref = Process.monitor(worker_pid)
    assert_receive {:DOWN, ^ref, :process, ^worker_pid, _reason}, 1_000
    await_active(runner, 0)

    assert_receive {:telemetry, [:ab_graph, :layout, :exception], _, %{reason: :timeout}}
  end

  test "the default runner timeout bounds a call that passes no :timeout" do
    %{runner: runner} = start_runner(default_timeout: 30)
    test_pid = self()

    assert {:error, :timeout} =
             Runner.run(runner, %{operation: :layout}, fn ->
               send(test_pid, {:w, self()})
               receive do: (:never -> {:ok, :never})
             end)

    assert_receive {:w, worker_pid}, 1_000
    ref = Process.monitor(worker_pid)
    assert_receive {:DOWN, ^ref, :process, ^worker_pid, _reason}, 1_000
    await_active(runner, 0)
  end

  test "isolates worker crashes and max_heap_size kills without taking down the runner (W1, W8)" do
    %{runner: runner, pid: runner_pid} = start_runner()

    crash_res =
      Runner.run(runner, %{operation: :layout, engine: :layered}, fn ->
        raise "boom"
      end)

    assert {:error, {:crashed, {%RuntimeError{message: "boom"}, _stack}}} = crash_res
    assert Process.alive?(runner_pid)
    await_active(runner, 0)

    heap_res =
      Runner.run(
        runner,
        %{operation: :layout, engine: :layered},
        fn ->
          big = Enum.to_list(1..500_000)
          {:ok, length(big)}
        end,
        max_heap_words: 50_000
      )

    assert {:error, {:crashed, :killed}} = heap_res
    assert Process.alive?(runner_pid)
    await_active(runner, 0)
  end

  test "the worker heap cap counts large off-heap binaries" do
    %{runner: runner} = start_runner()

    heap_res =
      Runner.run(
        runner,
        %{operation: :to_svg},
        fn ->
          big = :binary.copy(<<0>>, 16 * 1024 * 1024)
          :erlang.garbage_collect()
          {:ok, byte_size(big)}
        end,
        max_heap_words: 100_000
      )

    assert {:error, {:crashed, :killed}} = heap_res
    await_active(runner, 0)
  end

  test "a dead caller never frees a permit while its worker still runs, and the worker is stopped" do
    %{runner: runner, ts: ts_name} = start_runner(max_concurrency: 1)
    test_pid = self()

    {:ok, caller} =
      Task.Supervisor.start_child(ts_name, fn ->
        Runner.run(runner, %{operation: :layout}, blocking_job(test_pid, :w1), timeout: 5_000)
      end)

    assert_receive {:w1, worker1}, 1_000
    assert active(runner) == 1
    worker_ref = Process.monitor(worker1)

    caller_ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}, 1_000

    # Until worker1 is gone the single permit stays taken, so a second job is either
    # shed or runs strictly after worker1 has exited. It must never overlap.
    second = Runner.run(runner, %{operation: :layout}, fn -> {:ok, Process.alive?(worker1)} end)
    assert second in [{:error, :overloaded}, {:ok, false}]

    assert_receive {:DOWN, ^worker_ref, :process, ^worker1, :killed}, 1_000
    await_active(runner, 0)
    assert {:ok, false} = Runner.run(runner, %{}, fn -> {:ok, Process.alive?(worker1)} end)
  end

  test "a dead worker always releases its permit even while its caller is alive" do
    %{runner: runner} = start_runner(max_concurrency: 1)
    test_pid = self()

    caller =
      Task.async(fn ->
        Runner.run(runner, %{operation: :layout}, blocking_job(test_pid, :w), timeout: 5_000)
      end)

    assert_receive {:w, worker}, 1_000
    Process.exit(worker, :kill)
    assert {:error, {:crashed, :killed}} = Task.await(caller, 2_000)
    await_active(runner, 0)
  end

  test "killing only the runner stops its workers so the replacement starts with an accurate count" do
    %{runner: runner, pid: runner_pid} = start_runner(max_concurrency: 1)
    test_pid = self()

    caller =
      Task.async(fn ->
        Runner.run(runner, %{operation: :layout}, blocking_job(test_pid, :w), timeout: 5_000)
      end)

    assert_receive {:w, worker}, 1_000
    worker_ref = Process.monitor(worker)
    runner_ref = Process.monitor(runner_pid)
    Process.exit(runner_pid, :kill)

    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :killed}, 1_000
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}, 1_000
    assert {:error, :runner_unavailable} = Task.await(caller, 2_000)

    {:ok, g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
    deadline = System.monotonic_time(:millisecond) + 2_000
    assert {:ok, _res} = await_runner_ready(runner, g, deadline)
    assert active(runner) == 0
  end

  test "a normal runner stop kills a live worker before its deadline" do
    %{runner: runner, pid: runner_pid} = start_runner()
    owner = self()

    caller =
      Task.async(fn ->
        Runner.run(runner, %{}, blocking_job(owner, :normal_stop_worker), timeout: 5_000)
      end)

    assert_receive {:normal_stop_worker, worker}, 1_000
    monitor = Process.monitor(worker)
    assert :ok = GenServer.stop(runner_pid, :normal, 1_000)
    assert {:error, :runner_unavailable} = Task.await(caller, 1_000)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
  end

  test "an acquire that timed out while the runner was busy never creates a lease later" do
    %{runner: runner, pid: runner_pid} = start_runner(max_concurrency: 1)
    test_pid = self()

    :ok = :sys.suspend(runner_pid)

    caller =
      Task.async(fn ->
        Runner.run(
          runner,
          %{operation: :layout},
          fn ->
            send(test_pid, :stale_job_ran)
            {:ok, :ran}
          end,
          timeout: 25
        )
      end)

    assert {:error, :timeout} = Task.await(caller, 2_000)
    :ok = :sys.resume(runner_pid)

    # The status call is queued behind the stale request, so this observes its outcome.
    assert active(runner) == 0
    assert {:ok, :fresh} = Runner.run(runner, %{}, fn -> {:ok, :fresh} end)
    refute_received :stale_job_ran
  end

  test "the deadline bounds the whole call, including a stalled task supervisor" do
    %{runner: runner, ts_pid: ts_pid} = start_runner(max_concurrency: 1)
    test_pid = self()

    :ok = :sys.suspend(ts_pid)
    started = System.monotonic_time(:millisecond)

    result =
      Runner.run(
        runner,
        %{operation: :layout},
        fn ->
          send(test_pid, :late_job_ran)
          {:ok, :late}
        end,
        timeout: 25
      )

    elapsed = System.monotonic_time(:millisecond) - started
    assert result == {:error, :timeout}
    assert elapsed < 1_000

    :ok = :sys.resume(ts_pid)
    await_active(runner, 0)
    await_fresh_run(runner)
    refute_received :late_job_ran
  end

  test "a suspended starter supervisor cannot hold a caller past its deadline" do
    %{runner: runner, starter_pid: starter} = start_runner(max_concurrency: 1)
    owner = self()
    :ok = :sys.suspend(starter, 1_000)

    try do
      caller =
        Task.async(fn ->
          Runner.run(
            runner,
            %{},
            fn ->
              send(owner, :late_start_job)
              {:ok, :late}
            end,
            timeout: 150
          )
        end)

      wait_for(fn -> Process.info(starter, :message_queue_len) == {:message_queue_len, 1} end)
      assert {:ok, {:error, :timeout}} = Task.yield(caller, 500)
      await_active(runner, 0)
      assert {:error, :overloaded} = Runner.run(runner, %{}, fn -> {:ok, :unexpected} end)
    after
      :ok = :sys.resume(starter, 1_000)
    end

    drain_children(starter)
    await_fresh_run(runner)
    refute_received :late_start_job
  end

  test "expired worker starts cannot accumulate in a suspended supervisor, even across runner restart" do
    %{runner: runner, pid: runner_pid, ts_pid: workers} = start_runner(max_concurrency: 1)
    owner = self()

    job = fn ->
      send(owner, :late_worker_job)
      {:ok, :late}
    end

    :ok = :sys.suspend(workers, 1_000)

    try do
      caller = Task.async(fn -> Runner.run(runner, %{}, job, timeout: 300) end)
      wait_for(fn -> Process.info(workers, :message_queue_len) == {:message_queue_len, 1} end)
      assert {:error, :timeout} = Task.await(caller, 1_000)
      await_active(runner, 0)

      Process.exit(runner_pid, :kill)

      wait_for(fn ->
        replacement = GenServer.whereis(runner)
        is_pid(replacement) and replacement != runner_pid
      end)

      for _ <- 1..20 do
        assert {:error, :overloaded} = Runner.run(runner, %{}, job, timeout: 200)
      end

      assert {:message_queue_len, 1} = Process.info(workers, :message_queue_len)
      await_active(runner, 0)
    after
      :ok = :sys.resume(workers, 1_000)
    end

    drain_children(workers)
    await_fresh_run(runner)
    refute_received :late_worker_job
  end

  test "a suspended task supervisor never blocks active worker deadlines or cancellation" do
    %{runner: runner, ts_pid: ts_pid, id: id} = start_runner(max_concurrency: 3)

    on_exit(fn ->
      try do
        if Process.alive?(ts_pid), do: :sys.resume(ts_pid)
      catch
        :exit, _ -> :ok
      end
    end)

    caller_sup_name = {:via, Registry, {AB.Graph.Registry, {:caller_sup, id}}}
    start_supervised!({Task.Supervisor, name: caller_sup_name}, id: {:caller_sup, id})
    test_pid = self()

    # Worker 1 relies on the runner's deadline timer firing while ts_pid is suspended.
    caller1 =
      Task.async(fn ->
        Runner.run(runner, %{operation: :layout}, blocking_job(test_pid, :w1), timeout: 300)
      end)

    # Worker 2 is cancelled by its caller exiting while ts_pid is suspended.
    {:ok, caller2} =
      Task.Supervisor.start_child(caller_sup_name, fn ->
        Runner.run(runner, %{operation: :layout}, blocking_job(test_pid, :w2), timeout: 5_000)
      end)

    assert_receive {:w1, worker1}, 1_000
    assert_receive {:w2, worker2}, 1_000
    w1_mon = Process.monitor(worker1)
    w2_mon = Process.monitor(worker2)
    assert active(runner) == 2

    :ok = :sys.suspend(ts_pid)

    # Caller 3 tries to start a new worker under the suspended task supervisor.
    caller3 =
      Task.async(fn ->
        Runner.run(
          runner,
          %{operation: :layout},
          fn ->
            send(test_pid, :caller3_ran)
            {:ok, :unexpected}
          end,
          timeout: 500
        )
      end)

    # Proves the runner still answers status while caller3 is blocked on ts_pid.
    await_active(runner, 3)

    # Cancellation of worker2 still fires while ts_pid is suspended.
    Process.exit(caller2, :kill)
    assert_receive {:DOWN, ^w2_mon, :process, ^worker2, :killed}, 1_000

    # Worker 1's deadline timer still fires while ts_pid is suspended.
    assert_receive {:DOWN, ^w1_mon, :process, ^worker1, :killed}, 1_000
    assert {:error, :timeout} = Task.await(caller1, 1_500)

    # Caller 3 times out cleanly and all permits return to zero before ts_pid resumes.
    assert {:error, :timeout} = Task.await(caller3, 1_500)
    await_active(runner, 0)

    :ok = :sys.resume(ts_pid)
    assert {:ok, :recovered} = Runner.run(runner, %{}, fn -> {:ok, :recovered} end)
    refute_received :caller3_ran
  end

  test "treats a missing Registry as :runner_unavailable without raising ArgumentError" do
    {:ok, g} = Graph.from_spec(nodes: ["a"])
    {:ok, res} = Graph.layout(g, :layered)
    missing_reg = {:via, Registry, {AB.Graph.MissingRegistry, {:runner, make_ref()}}}

    assert {:error, :runner_unavailable} = Runner.status(missing_reg)
    assert {:error, :runner_unavailable} = Runner.run(missing_reg, %{}, fn -> {:ok, 1} end)
    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: missing_reg)
    assert {:error, :runner_unavailable} = Runner.render_svg(g, :layered, runner: missing_reg)
    assert {:error, :runner_unavailable} = Runner.to_svg(res, runner: missing_reg)
    assert {:error, :runner_unavailable} = Runner.start_link(name: missing_reg)

    # Missing Registry on the configured task_supervisor also returns :runner_unavailable.
    ts_missing_reg = {:via, Registry, {AB.Graph.MissingRegistry, {:ts, make_ref()}}}
    id = make_ref()
    runner2 = Runner.via(id)
    start_supervised!({Runner, name: runner2, task_supervisor: ts_missing_reg}, id: id)
    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: runner2)
    assert active(runner2) == 0

    # Malformed via-tuple is rejected as an invalid option rather than raising.
    assert {:error, {:invalid_option, :runner, {:via, Registry, :bad}}} =
             Runner.status({:via, Registry, :bad})
  end

  test "rejects timeouts and heap caps beyond sane limits and accepts max_timeout" do
    %{runner: runner} = start_runner()
    {:ok, g} = Graph.from_spec(nodes: ["a"])
    over_max = Runner.max_timeout() + 1
    huge = Integer.pow(10, 20)

    assert {:error, {:invalid_option, :timeout, ^over_max}} = Runner.status(runner, over_max)
    assert {:error, {:invalid_option, :timeout, ^huge}} = Runner.status(runner, huge)

    assert {:error, {:invalid_option, :timeout, ^over_max}} =
             Runner.run(runner, %{}, fn -> {:ok, 1} end, timeout: over_max)

    assert {:error, {:invalid_option, :timeout, ^huge}} =
             Runner.layout(g, :layered, runner: runner, timeout: huge)

    assert {:error, {:invalid_option, :default_timeout, ^over_max}} =
             Runner.start_link(default_timeout: over_max)

    assert {:error, {:invalid_option, :max_heap_words, ^huge}} =
             Runner.run(runner, %{}, fn -> {:ok, 1} end, max_heap_words: huge)

    assert {:error, {:invalid_option, :default_max_heap_words, ^huge}} =
             Runner.start_link(default_max_heap_words: huge)

    assert {:error, {:invalid_option, :max_concurrency, 100_000}} =
             Runner.start_link(max_concurrency: 100_000)

    max_t = Runner.max_timeout()
    assert {:ok, %{active: 0}} = Runner.status(runner, max_t)
    assert {:ok, :ok} = Runner.run(runner, %{}, fn -> {:ok, :ok} end, timeout: max_t)
  end

  test "emits standard :telemetry events to attached handlers without a callback hook" do
    %{runner: runner} = start_runner()
    tag = make_ref()
    handler_id = {:ab_graph_runner_telemetry_test, tag}
    test_pid = self()

    events = [
      [:ab_graph, :layout, :start],
      [:ab_graph, :layout, :stop],
      [:ab_graph, :layout, :rejected],
      [:ab_graph, :layout, :exception]
    ]

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        &__MODULE__.handle_telemetry_event/4,
        {tag, test_pid}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    meta = %{operation: :layout, engine: :layered, test_tag: tag}
    assert {:ok, :done} = Runner.run(runner, meta, fn -> {:ok, :done} end)

    assert_receive {:real_telemetry, [:ab_graph, :layout, :start], %{system_time: _},
                    %{test_tag: ^tag}},
                   1_000

    assert_receive {:real_telemetry, [:ab_graph, :layout, :stop], %{duration_ms: _},
                    %{test_tag: ^tag, status: :ok}},
                   1_000

    assert {:error, {:budget_exceeded, :max_nodes, 3, 2}} =
             Runner.run(runner, meta, fn -> {:error, {:budget_exceeded, :max_nodes, 3, 2}} end)

    assert_receive {:real_telemetry, [:ab_graph, :layout, :rejected], %{duration: _},
                    %{test_tag: ^tag, reason: {:budget_exceeded, :max_nodes, 3, 2}}},
                   1_000

    assert {:error, {:crashed, {%RuntimeError{message: "tel boom"}, _}}} =
             Runner.run(runner, meta, fn -> raise "tel boom" end)

    assert_receive {:real_telemetry, [:ab_graph, :layout, :exception], %{duration: _},
                    %{test_tag: ^tag, reason: {:crashed, _}}},
                   1_000

    assert {:error, {:invalid_argument, :emit, _}} = Telemetry.emit([], %{}, %{})
  end

  for observer <- [:hook, :standard] do
    @tag observer: observer
    test "a stalled #{observer} start observer cannot hold a timed-out caller", %{
      observer: observer
    } do
      tag = make_ref()
      owner = self()

      opts =
        case observer do
          :hook ->
            [
              on_telemetry: fn event, meas, meta ->
                stall_telemetry(event, meas, meta, {tag, owner})
              end
            ]

          :standard ->
            :ok =
              :telemetry.attach(
                tag,
                [:ab_graph, :layout, :start],
                &__MODULE__.stall_telemetry/4,
                {tag, owner}
              )

            on_exit(fn -> :telemetry.detach(tag) end)
            []
        end

      %{runner: runner} = start_runner(opts)

      caller =
        Task.async(fn ->
          Runner.run(runner, %{test_tag: tag}, blocking_job(owner, :stalled_observer_job),
            timeout: 150
          )
        end)

      assert_receive {:observer_stalled, ^tag, observer_pid}, 1_000

      try do
        assert {:ok, {:error, :timeout}} = Task.yield(caller, 500)
        await_active(runner, 0)
      after
        send(observer_pid, {:release_observer, tag})
      end
    end
  end

  def stall_telemetry([:ab_graph, :layout, :start], _meas, %{test_tag: tag}, {tag, owner}) do
    send(owner, {:observer_stalled, tag, self()})

    receive do
      {:release_observer, ^tag} -> :ok
    after
      2_000 -> :ok
    end
  end

  def stall_telemetry(_event, _meas, _meta, _config), do: :ok

  test "returns tagged errors when the runner or task supervisor is down or slow" do
    {:ok, g} = Graph.from_spec(nodes: ["a"])

    missing = Runner.via(make_ref())
    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: missing)
    assert {:error, :runner_unavailable} = Runner.status(missing)

    %{runner: runner_name, pid: runner_pid, id: id} = start_runner()
    :ok = stop_supervised!({:runner, id})
    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: runner_name)
    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: runner_pid)

    ts_down = {:via, Registry, {AB.Graph.Registry, {:missing_ts, make_ref()}}}
    id2 = make_ref()
    runner2 = Runner.via(id2)
    start_supervised!({Runner, name: runner2, task_supervisor: ts_down}, id: id2)

    assert {:error, :runner_unavailable} = Runner.layout(g, :layered, runner: runner2)
    assert active(runner2) == 0

    # A process that never answers yields {:error, :timeout} for the caller.
    test_pid = self()

    stub =
      start_supervised!(
        {Task,
         fn ->
           send(test_pid, {:stub_ready, self()})
           receive do: (:stop -> :ok)
         end},
        id: :stub
      )

    assert_receive {:stub_ready, ^stub}, 1_000
    assert {:error, :timeout} = Runner.layout(g, :layered, runner: stub, timeout: 25)
    assert {:error, :timeout} = Runner.status(stub, 25)
  end

  test "wrappers and run/4 return tagged errors for malformed input instead of raising" do
    %{runner: runner} = start_runner()

    assert {:error, {:invalid_graph_field, :nodes, []}} =
             Runner.layout(%Graph{nodes: []}, :layered, runner: runner)

    assert {:error, {:invalid_graph, "nope"}} = Runner.layout("nope", :layered, runner: runner)

    assert {:error, {:invalid_graph_field, :edges, nil}} =
             Runner.render_svg(%Graph{edges: nil}, :layered, runner: runner)

    improper_nodes = [:bad | :tail]
    malformed = %Result{layout: :layered, width: 1.0, height: 1.0, nodes: improper_nodes}

    assert {:error, {:invalid_result, :nodes, ^improper_nodes}} =
             Runner.to_svg(malformed, runner: runner)

    missing_module = {:via, AB.Graph.MissingViaModule, :key}
    assert {:error, :runner_unavailable} = Runner.status(missing_module, 100)

    assert {:error, :runner_unavailable} =
             Runner.run(missing_module, %{}, fn -> {:ok, :unexpected} end)

    bad_result = %Result{layout: :layered, width: 1.0, height: 1.0, nodes: nil}
    assert {:error, {:invalid_result, :nodes, nil}} = Runner.to_svg(bad_result, runner: runner)
    assert {:error, {:invalid_result, :result, :nope}} = Runner.to_svg(:nope, runner: runner)

    assert {:error, {:invalid_options, [:bad]}} = Runner.layout(%Graph{}, :layered, [:bad])

    assert {:error, {:invalid_option, :timeout, 0}} =
             Runner.run(runner, %{}, fn -> :ok end, timeout: 0)

    assert {:error, {:invalid_option, :runner, 42}} = Runner.run(42, %{}, fn -> {:ok, 1} end)
    assert {:error, {:invalid_argument, :run, _}} = Runner.run(runner, :meta, :not_a_fun)

    assert {:error, {:bad_return, :oops}} = Runner.run(runner, %{}, fn -> :oops end)
    await_active(runner, 0)
  end

  test "rejects invalid start options with a tagged reason" do
    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_option, :max_concurrency, 0}} =
             Runner.start_link(max_concurrency: 0)

    assert {:error, {:invalid_option, :default_timeout, :x}} =
             Runner.start_link(default_timeout: :x)
  end

  test "emits rejected telemetry when graph work budgets are exceeded" do
    %{runner: runner} = start_runner(on_telemetry: telemetry_hook())

    {:ok, g} = Graph.from_spec(nodes: ["a", "b", "c"])

    assert {:error, {:budget_exceeded, :max_nodes, 3, 2}} =
             Runner.layout(g, :layered, runner: runner, max_nodes: 2)

    assert_receive {:telemetry, [:ab_graph, :layout, :rejected], _,
                    %{reason: {:budget_exceeded, :max_nodes, 3, 2}}},
                   1_000
  end

  test "chaos: runner and both task supervisors restart under load (W1, W8)" do
    id = make_ref()
    starter = {:via, Registry, {AB.Graph.Registry, {:chaos_starter, id}}}
    workers = {:via, Registry, {AB.Graph.Registry, {:chaos_workers, id}}}
    runner = Runner.via(id)

    children = [
      Supervisor.child_spec({Task.Supervisor, name: starter}, id: :starter),
      Supervisor.child_spec({Task.Supervisor, name: workers}, id: :workers),
      {Runner,
       name: runner, starter_supervisor: starter, task_supervisor: workers, max_concurrency: 2}
    ]

    start_supervised!(%{
      id: :chaos_tree,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    })

    owner = self()

    for victim <- [runner, workers, starter] do
      callers =
        for i <- 1..2 do
          Task.async(fn ->
            Runner.run(runner, %{}, blocking_job(owner, {:chaos_worker, i}), timeout: 4_000)
          end)
        end

      monitors =
        for i <- 1..2 do
          assert_receive {{:chaos_worker, ^i}, worker}, 1_000
          {worker, Process.monitor(worker)}
        end

      assert {:error, :overloaded} = Runner.run(runner, %{}, fn -> {:ok, :unexpected} end)
      old = GenServer.whereis(victim)
      old_runner = GenServer.whereis(runner)
      Process.exit(old, :kill)

      for {worker, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}, 1_000
      end

      for caller <- callers do
        assert {:error, _reason} = Task.await(caller, 1_000)
      end

      wait_for(fn ->
        new = GenServer.whereis(victim)
        new_runner = GenServer.whereis(runner)
        is_pid(new) and new != old and is_pid(new_runner) and new_runner != old_runner
      end)

      assert {:ok, :recovered} = Runner.run(runner, %{}, fn -> {:ok, :recovered} end)
      await_active(runner, 0)
    end
  end

  defp await_fresh_run(runner) do
    wait_for(fn ->
      case Runner.run(runner, %{}, fn -> {:ok, :fresh} end, timeout: 500) do
        {:ok, :fresh} -> true
        {:error, :overloaded} -> false
      end
    end)
  end

  defp drain_children(supervisor) do
    wait_for(fn -> GenServer.call(supervisor, :which_children, 250) == [] end)
  end

  defp wait_for(predicate, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    unless predicate.() do
      assert System.monotonic_time(:millisecond) < deadline
      :erlang.yield()
      wait_for(predicate, deadline)
    end
  end

  def handle_telemetry_event(event, meas, meta, {tag, pid}) do
    if Map.get(meta, :test_tag) == tag do
      send(pid, {:real_telemetry, event, meas, meta})
    end
  end

  defp await_runner_ready(runner, g, deadline_ms) do
    case Runner.layout(g, :layered, runner: runner) do
      {:ok, _res} = ok ->
        ok

      {:error, :runner_unavailable} ->
        if System.monotonic_time(:millisecond) < deadline_ms do
          :erlang.yield()
          await_runner_ready(runner, g, deadline_ms)
        else
          {:error, :runner_unavailable}
        end

      other ->
        other
    end
  end
end
