defmodule AB.Observe.ChaosTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.Observe.Chaos
  alias AB.Observe.Chaos.Report
  alias AB.Observe.Telemetry.Collector

  defmodule SupervisorProxy do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      Process.set_label(:chaos_test_supervisor_proxy)
      {:ok, opts}
    end

    @impl true
    def handle_call(:which_children, from, {root, stall?} = state) do
      GenServer.reply(from, GenServer.call(root, :which_children, 1_000))

      if stall? do
        # Let the tree snapshot succeed while the subsequent state read times out.
        receive do
          :resume -> :ok
        after
          5_000 -> :ok
        end
      end

      {:noreply, state}
    end
  end

  defp name(tag), do: :"chaos_#{tag}_#{System.unique_integer([:positive])}"

  defp agent(id, name) do
    %{id: id, start: {Agent, :start_link, [fn -> 0 end, [name: name]]}}
  end

  defp sup(id, children, opts) do
    flags = Keyword.merge([strategy: :one_for_one, max_restarts: 1_000, max_seconds: 1], opts)
    %{id: id, type: :supervisor, start: {Supervisor, :start_link, [children, flags]}}
  end

  # root: a, b, nested(c, d)
  defp start_tree(opts \\ []) do
    names = Map.new([:a, :b, :c, :d], &{&1, name(&1)})

    nested =
      sup(:nested, [agent(:c, names.c), agent(:d, names.d)], Keyword.get(opts, :nested, []))

    root =
      sup(:root, [agent(:a, names.a), agent(:b, names.b), nested], Keyword.get(opts, :root, []))

    pid = start_supervised!(Map.put(root, :restart, :temporary), id: make_ref())
    {pid, names}
  end

  defp load(names) do
    fn -> for {_, name} <- names, do: Agent.get(name, & &1, 100) end
  end

  defp all_alive(names) do
    fn -> Enum.all?(names, fn {_, name} -> is_pid(Process.whereis(name)) end) end
  end

  test "a tree under load converges after random kills (W1, W8)" do
    {sup, names} = start_tree()
    started = :atomics.new(1, [])
    inner = load(names)

    load = fn ->
      :atomics.add(started, 1, 1)
      inner.()
    end

    # Convergence also waits for a fourth load call to start. With three
    # tasks, one task has then finished a call, so the load counters never
    # depend on how fast the kills happened to be.
    check = fn -> all_alive(names).() and :atomics.get(started, 1) >= 4 end

    assert {:ok, %Report{} = report} =
             Chaos.run(sup, kills: 15, load: load, concurrency: 3, check: check)

    assert report.converged?
    assert report.root_alive?
    assert report.failure == nil
    assert report.intensity_exceeded == []
    assert length(report.kills) == 15
    assert Enum.all?(report.kills, &(&1.type == :worker and &1.path != []))
    assert report.load_runs + report.load_failures > 0
    assert is_integer(report.seed)
    assert is_integer(report.convergence_ms)
    assert Process.alive?(sup)
  end

  test "the same seed kills the same sequence" do
    {first, _} = start_tree()
    {second, _} = start_tree()

    assert {:ok, one} = Chaos.run(first, kills: 12, seed: 42)
    assert {:ok, two} = Chaos.run(second, kills: 12, seed: 42)
    assert one.seed == 42
    assert Enum.map(one.kills, & &1.path) == Enum.map(two.kills, & &1.path)
  end

  test "killing supervisors is allowed and is not an intensity failure" do
    {sup, names} = start_tree()

    assert {:ok, report} =
             Chaos.run(sup, kills: 3, include: :supervisors, check: all_alive(names))

    assert Enum.all?(report.kills, &(&1.path == [:nested]))
  end

  test "back-to-back kills without settling still converge" do
    {sup, names} = start_tree()

    assert {:ok, report} =
             Chaos.run(sup, kills: 10, include: :all, settle: false, check: all_alive(names))

    assert length(report.kills) == 10
  end

  test "a sibling supervisor can restart normally under grouped strategies" do
    for strategy <- [:rest_for_one, :one_for_all] do
      nested = sup(:nested, [], [])
      root = sup(:root, [agent(:store, name(:store)), nested], strategy: strategy)
      pid = start_supervised!(root, id: make_ref())
      {:nested, before_kill, _, _} = List.keyfind(Supervisor.which_children(pid), :nested, 0)

      assert {:ok, %Report{intensity_exceeded: [], converged?: true}} =
               Chaos.run(pid, kills: 1, include: :workers)

      {:nested, after_kill, _, _} = List.keyfind(Supervisor.which_children(pid), :nested, 0)
      assert before_kill != after_kill
    end
  end

  test "a strategy override classifies sibling restarts with an unrecognized state" do
    {proxy, root} = start_supervisor_proxy(false)
    {:nested, before_kill, _, _} = List.keyfind(Supervisor.which_children(root), :nested, 0)

    assert {:ok, %Report{converged?: true, kills: [%{path: [:store]}]}} =
             Chaos.run(proxy, kills: 1, strategies: %{[] => :one_for_all})

    {:nested, after_kill, _, _} = List.keyfind(Supervisor.which_children(root), :nested, 0)
    assert before_kill != after_kill
  end

  test "an unrecognized supervisor state fails before any kills" do
    {proxy, _root} = start_supervisor_proxy(false)

    assert {:error, %Report{failure: {:strategy_unavailable, [], :unrecognized_state}, kills: []}} =
             Chaos.run(proxy, kills: 1)
  end

  test "a supervisor state read timeout fails before any kills" do
    {proxy, _root} = start_supervisor_proxy(true)

    try do
      assert {:error, %Report{failure: {:strategy_unavailable, [], :timeout}, kills: []}} =
               Chaos.run(proxy, kills: 1, call_timeout: 500)
    after
      send(proxy, :resume)
    end
  end

  defp start_supervisor_proxy(stall?) do
    nested = sup(:nested, [], [])

    root =
      start_supervised!(sup(:root, [agent(:store, name(:store)), nested], strategy: :one_for_all))

    {start_supervised!({SupervisorProxy, {root, stall?}}), root}
  end

  test "dynamic supervisors use the one-for-one strategy" do
    dynamic = start_supervised!(DynamicSupervisor)
    nested = sup(:nested, [agent(:a, name(:a)), sup(:leaf, [], [])], strategy: :one_for_all)
    assert {:ok, _} = DynamicSupervisor.start_child(dynamic, nested)
    assert {:ok, _} = DynamicSupervisor.start_child(dynamic, agent(:store, name(:store)))

    assert {:ok, %Report{kills: [%{type: :worker}]}} = Chaos.run(dynamic, kills: 1)
  end

  test "back-to-back kills wait for a restarting candidate without using a stale pid" do
    test = self()
    starts = :atomics.new(1, [])

    start = fn ->
      attempt = :atomics.add_get(starts, 1, 1)
      if attempt == 2, do: send(test, {:restart_held, self()})

      if attempt == 2 do
        receive do
          :resume_restart -> :ok
        after
          1_000 -> raise "test did not release restart"
        end

        {:error, :retry_start}
      else
        Supervisor.start_link([], strategy: :one_for_one)
      end
    end

    nested = %{id: :nested, type: :supervisor, start: {:erlang, :apply, [start, []]}}
    root = start_supervised!(sup(:root, [nested], []))
    tasks = start_supervised!(Task.Supervisor)

    run =
      Task.Supervisor.async_nolink(tasks, fn ->
        Chaos.run(root, kills: 2, include: :supervisors, settle: false)
      end)

    assert_receive {:restart_held, ^root}
    assert_queued_tree_snapshot(root, 1_000)
    send(root, :resume_restart)
    assert {:ok, %Report{kills: [%{pid: first}, %{pid: second}]}} = Task.await(run, 5_000)
    assert first != second
    refute Process.alive?(first)
    refute Process.alive?(second)
  end

  defp assert_queued_tree_snapshot(root, attempts) do
    {:messages, messages} = Process.info(root, :messages)

    unless Enum.any?(messages, &match?({:"$gen_call", _, :which_children}, &1)) do
      assert attempts > 0, "chaos did not ask for another tree snapshot"

      receive do
      after
        1 -> assert_queued_tree_snapshot(root, attempts - 1)
      end
    end
  end

  test "a nested supervisor exceeding its restart intensity is reported" do
    nested = sup(:nested, [agent(:c, name(:c))], max_restarts: 0)
    root = sup(:root, [nested], [])
    sup = start_supervised!(Map.put(root, :restart, :temporary), id: make_ref())

    assert {:error, report} = Chaos.run(sup, kills: 1)
    refute report.converged?
    assert report.root_alive?
    assert report.intensity_exceeded == [[:nested]]
    assert report.failure == {:intensity_exceeded, [[:nested]]}
  end

  test "a root that exceeds its restart intensity is reported as down" do
    # Only direct workers, so the first kill is always a restart the root
    # must make, and max_restarts: 0 exceeds it whatever the timing. (A worker
    # under a nested supervisor would be restarted there, never reaching it.)
    root = sup(:root, [agent(:a, name(:a)), agent(:b, name(:b))], max_restarts: 0)
    sup = start_supervised!(Map.put(root, :restart, :temporary), id: make_ref())

    assert {:error, report} = Chaos.run(sup, kills: 3)
    assert {:root_down, :shutdown} = report.failure
    assert [_one_kill] = report.kills
    refute report.root_alive?
    refute report.converged?
  end

  test "a failing check prevents convergence" do
    {sup, _names} = start_tree()

    assert {:error, report} = Chaos.run(sup, kills: 0, check: fn -> :nope end, deadline_ms: 20)
    assert {:not_converged, {:check_failed, :nope}} = report.failure

    assert {:error, report} =
             Chaos.run(sup, kills: 0, check: fn -> raise "broken" end, deadline_ms: 20)

    assert {:not_converged, {:check_failed, {:error, %RuntimeError{}}}} = report.failure
  end

  test "load failures are counted without stopping the run" do
    {sup, _names} = start_tree()
    calls = :atomics.new(1, [])

    load = fn ->
      :atomics.add(calls, 1, 1)
      raise "load failed"
    end

    assert {:ok, report} =
             Chaos.run(sup, kills: 2, load: load, check: fn -> :atomics.get(calls, 1) >= 3 end)

    assert report.load_failures >= 2
    assert report.load_runs == 0
  end

  test "missing supervisors and empty trees are reported" do
    assert {:error, %Report{failure: :noproc}} = Chaos.run(name(:nobody))

    empty = start_supervised!(sup(:empty, [], []), id: make_ref())
    assert {:error, %Report{failure: :no_candidates}} = Chaos.run(empty, kills: 1)
    assert {:ok, %Report{kills: []}} = Chaos.run(empty, kills: 0)
  end

  test "emits kill and run telemetry" do
    {sup, _names} = start_tree()
    test = self()
    AB.Observe.Log.put_context(rung: 5, run: "chaos-run", agent: "chaos-agent")

    ref =
      Collector.attach([[:ab, :observe, :chaos, :kill], [:ab, :observe, :chaos, :run]],
        filter: fn {_, _, meta} -> meta[:seed] == 7 or (meta[:path] != nil and self() == test) end
      )

    on_exit(fn -> Collector.detach(ref) end)

    assert {:ok, _} = Chaos.run(sup, kills: 2, seed: 7)

    assert [
             {[:ab, :observe, :chaos, :kill], %{count: 1},
              %{path: _, type: :worker, rung: 5, run: "chaos-run", agent: "chaos-agent"}},
             {[:ab, :observe, :chaos, :kill], _, _},
             {[:ab, :observe, :chaos, :run], %{kills: 2, duration: _},
              %{converged: true, rung: 5, run: "chaos-run", agent: "chaos-agent"}}
           ] = Collector.flush(ref)
  end

  test "rejects invalid options" do
    {sup, _names} = start_tree()

    for opts <- [
          [kills: -1],
          [load: :nope],
          [concurrency: 0],
          [include: :everything],
          [settle: :maybe],
          [seed: 1.5],
          [deadline_ms: 0],
          [call_timeout: :infinity],
          [strategies: []],
          [strategies: %{root: :one_for_one}],
          [strategies: %{[:nested | :bad] => :one_for_one}],
          [strategies: %{[] => :unknown}],
          [unknown: true]
        ] do
      assert_raise ArgumentError, fn -> Chaos.run(sup, opts) end
    end
  end
end
