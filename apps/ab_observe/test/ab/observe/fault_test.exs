defmodule AB.Observe.FaultTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Fault
  alias AB.Observe.Telemetry.Collector

  # Unique point names keep async tests apart even for :global faults.
  defp point, do: [:fault_test, :"p#{System.unique_integer([:positive])}"]

  defp inject(name, action, opts \\ []) do
    ref = Fault.inject(name, action, opts)
    on_exit(fn -> Fault.clear(ref) end)
    ref
  end

  test "a point without faults is a no-op" do
    assert Fault.point(point()) == :ok
    assert Fault.point(:plain_atom_point, %{any: :metadata}) == :ok
    assert Fault.run(point(), fn -> :result end) == :result
  end

  test "error_at makes the point return the error until cleared" do
    name = point()
    ref = Fault.error_at(name, :enospc)

    assert Fault.point(name) == {:error, :enospc}
    assert Fault.run(name, %{}, fn -> flunk("must not run") end) == {:error, :enospc}
    assert Fault.hits(ref) == 2

    assert Fault.clear(ref) == :ok
    assert Fault.clear(ref) == :ok
    assert Fault.point(name) == :ok
    assert Fault.hits(ref) == 0
  end

  test "raise_at raises the default error or a given exception" do
    name = point()
    ref = inject(name, :raise)
    error = assert_raise AB.Observe.Fault.Error, fn -> Fault.point(name) end
    assert Exception.message(error) =~ inspect(name)
    Fault.clear(ref)

    other = point()
    other_ref = Fault.raise_at(other, %ArgumentError{message: "custom"})
    on_exit(fn -> Fault.clear(other_ref) end)
    assert_raise ArgumentError, "custom", fn -> Fault.point(other) end
  end

  test "crash_at exits the caller with the default or a given reason" do
    Process.flag(:trap_exit, true)
    name = point()
    inject(name, :crash, scope: :global)

    pid = spawn_link(fn -> Fault.point(name) end)
    assert_receive {:EXIT, ^pid, {:injected_fault, ^name}}

    other = point()
    other_ref = Fault.crash_at(other, :disk_on_fire, scope: :global)
    on_exit(fn -> Fault.clear(other_ref) end)
    pid = spawn_link(fn -> Fault.point(other) end)
    assert_receive {:EXIT, ^pid, :disk_on_fire}
  end

  test "crash_at :kill cannot be trapped" do
    Process.flag(:trap_exit, true)
    name = point()
    ref = Fault.crash_at(name, :kill, scope: :global)
    on_exit(fn -> Fault.clear(ref) end)

    pid =
      spawn_link(fn ->
        Process.flag(:trap_exit, true)
        Fault.point(name)
      end)

    assert_receive {:EXIT, ^pid, :killed}
  end

  test "delay_at blocks on the test clock without real sleeping" do
    clock = TestClock.clock(start_supervised!(TestClock))
    name = point()
    ref = Fault.delay_at(name, clock, 5_000)
    on_exit(fn -> Fault.clear(ref) end)

    task = Task.async(fn -> Fault.run(name, fn -> :done end) end)
    assert :ok = TestClock.await_pending(clock, 1)
    assert Task.yield(task, 0) == nil
    TestClock.advance(clock, 5_000)
    assert Task.await(task) == :done
  end

  test "apply runs a function with the point metadata" do
    name = point()
    inject(name, {:apply, fn %{path: path} -> {:error, {:denied, path}} end})
    assert Fault.point(name, %{path: "a"}) == {:error, {:denied, "a"}}
  end

  test ":times limits how often a fault fires" do
    name = point()
    ref = inject(name, {:error, :ebusy}, times: 2)
    assert Fault.point(name) == {:error, :ebusy}
    assert Fault.point(name) == {:error, :ebusy}
    assert Fault.point(name) == :ok
    assert Fault.hits(ref) == 2
  end

  test ":when selects calls by metadata without using up hits" do
    name = point()
    ref = inject(name, {:error, :eacces}, when: &(&1[:path] == "locked"), times: 1)
    assert Fault.point(name, %{path: "free"}) == :ok
    assert Fault.point(name, %{path: "locked"}) == {:error, :eacces}
    assert Fault.point(name, %{path: "locked"}) == :ok
    assert Fault.hits(ref) == 1
  end

  test "the newest matching injection wins" do
    name = point()
    inject(name, {:error, :old})
    inject(name, {:error, :new})
    assert Fault.point(name) == {:error, :new}
  end

  describe "scope" do
    test ":owner covers the owner, its tasks and its supervised children only" do
      name = point()
      inject(name, {:error, :scoped})
      test = self()

      assert Task.await(Task.async(fn -> Fault.point(name) end)) == {:error, :scoped}

      agent = start_supervised!({Agent, fn -> nil end})
      assert Agent.get(agent, fn _ -> Fault.point(name) end) == {:error, :scoped}

      stranger = spawn(fn -> send(test, {:stranger, Fault.point(name)}) end)
      assert_receive {:stranger, :ok}
      refute Process.alive?(stranger)
    end

    test ":global and {:pids, pids} reach the chosen processes" do
      name = point()
      inject(name, {:error, :everywhere}, scope: :global)
      test = self()
      spawn(fn -> send(test, {:global, Fault.point(name)}) end)
      assert_receive {:global, {:error, :everywhere}}

      other = point()

      target =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :go -> send(test, {:target, Fault.point(other)})
             after
               1_000 -> exit(:test_timeout)
             end
           end}
        )

      inject(other, {:error, :picked}, scope: {:pids, [target]})
      assert Fault.point(other) == :ok
      send(target, :go)
      assert_receive {:target, {:error, :picked}}
    end

    test "owner-scoped faults are cleared when the owner exits" do
      name = point()
      test = self()

      owner =
        start_supervised!(
          {Task,
           fn ->
             ref = Fault.error_at(name, :gone_soon, scope: :owner)
             {:error, :gone_soon} = Fault.point(name)
             send(test, {:injected, ref})

             receive do
               :exit -> :ok
             after
               1_000 -> exit(:test_timeout)
             end
           end}
        )

      assert_receive {:injected, ref}
      assert Fault.hits(ref) == 1
      monitor = Process.monitor(owner)
      send(owner, :exit)
      assert_receive {:DOWN, ^monitor, :process, ^owner, _}

      assert eventually(fn -> Fault.hits(ref) == 0 end)
      assert :persistent_term.get({Fault, name}, []) == []
    end
  end

  test "a triggered fault emits telemetry" do
    name = point()
    AB.Observe.Log.put_context(rung: 5, run: "fault-run", agent: "fault-agent")

    events =
      Collector.attach([[:ab, :observe, :fault, :triggered]],
        filter: fn {_, _, m} -> m.point == name end
      )

    on_exit(fn -> Collector.detach(events) end)
    inject(name, {:error, :x})

    Fault.point(name)

    assert [
             {_, %{count: 1},
              %{point: ^name, action: :error, rung: 5, run: "fault-run", agent: "fault-agent"}}
           ] = Collector.flush(events)
  end

  test "invalid injections raise" do
    bad = [
      {"string", {:error, :x}, []},
      {[:ok, "x"], {:error, :x}, []},
      {[:ok | :bad], :raise, []},
      {[], {:error, :x}, []},
      {point(), :explode, []},
      {point(), {:raise, :not_an_exception}, []},
      {point(), {:delay, :no_clock, 5}, []},
      {point(), {:apply, fn -> :ok end}, []},
      {point(), {:error, :x}, times: 0},
      {point(), {:error, :x}, scope: :nobody},
      {point(), {:error, :x}, scope: {:pids, [:not_pid]}},
      {point(), :raise, scope: {:pids, [self() | :bad]}},
      {point(), {:error, :x}, when: :not_fun},
      {point(), {:error, :x}, unknown: 1}
    ]

    for {name, action, opts} <- bad do
      assert_raise ArgumentError, fn -> Fault.inject(name, action, opts) end
    end
  end

  test "many processes injecting at one point at once lose no rules" do
    name = point()

    refs =
      1..50
      |> Task.async_stream(fn i -> Fault.error_at(name, i, scope: :global) end,
        max_concurrency: 50
      )
      |> Enum.map(fn {:ok, ref} -> ref end)

    on_exit(fn -> Enum.each(refs, &Fault.clear/1) end)
    assert length(:persistent_term.get({Fault, name})) == 50
  end

  test "points are safe to hit from many processes at once" do
    name = point()
    ref = inject(name, {:error, :limited}, times: 25, scope: :global)

    results =
      1..100
      |> Task.async_stream(fn _ -> Fault.point(name) end, max_concurrency: 100)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == {:error, :limited})) == 25
    assert Fault.hits(ref) == 25
  end

  # Each server call lets the server handle the DOWN it may not have seen yet.
  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        _ = :sys.get_state(AB.Observe.Fault.Server, 1_000)
        eventually(fun, attempts - 1)
    end
  end

  property "a fault with :times n fires exactly n times" do
    check all(times <- integer(1..20), calls <- integer(0..40)) do
      name = point()
      ref = Fault.error_at(name, :x, times: times)
      results = for _ <- 1..calls//1, do: Fault.point(name)
      Fault.clear(ref)

      assert Enum.count(results, &(&1 == {:error, :x})) == min(times, calls)
      assert Enum.drop(results, times) |> Enum.all?(&(&1 == :ok))
    end
  end
end
