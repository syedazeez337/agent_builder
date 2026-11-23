defmodule AB.Observe.ClockTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Observe.Clock
  alias AB.Observe.Clock.Test, as: TestClock

  defp test_clock(opts \\ []) do
    server = start_supervised!({TestClock, opts}, id: make_ref())
    TestClock.clock(server)
  end

  describe "system clock" do
    test "delegates to the BEAM" do
      clock = Clock.system()
      first = Clock.monotonic_time(clock, :native)
      assert Clock.monotonic_time(clock, :native) >= first
      assert abs(Clock.system_time(clock) - System.system_time(:millisecond)) < 60_000

      ref = Clock.send_after(clock, self(), :tick, 0)
      assert_receive :tick
      assert Clock.cancel_timer(clock, ref) == false

      ref = Clock.send_after(clock, self(), :later, 60_000)
      assert is_integer(Clock.cancel_timer(clock, ref))
      assert :ok = Clock.sleep(clock, 0)
    end
  end

  describe "test clock" do
    test "starts at the configured times and converts units" do
      clock = test_clock(monotonic_ms: 10, system_ms: 1_000)
      assert Clock.monotonic_time(clock) == 10
      assert Clock.monotonic_time(clock, :microsecond) == 10_000
      assert Clock.system_time(clock, :second) == 1
      assert Clock.remaining(clock, 25) == 15
      assert Clock.remaining(clock, 5) == 0
    end

    test "advance moves both times and fires due timers in deadline order" do
      clock = test_clock()
      Clock.send_after(clock, self(), :b, 20)
      Clock.send_after(clock, self(), :a, 10)
      Clock.send_after(clock, self(), :a2, 10)
      Clock.send_after(clock, self(), :c, 30)

      assert :ok = TestClock.advance(clock, 19)
      assert Clock.monotonic_time(clock) == 19
      assert_received :a
      assert_received :a2
      refute_received :b

      assert :ok = TestClock.advance(clock, 11)
      assert_received :b
      assert_received :c
      assert TestClock.pending(clock) == 0
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "messages arrive in deadline order, ties in scheduling order" do
      clock = test_clock()
      for {name, ms} <- [c: 3, a: 1, b: 1, d: 2], do: Clock.send_after(clock, self(), name, ms)
      TestClock.advance(clock, 3)
      assert {:messages, [:a, :b, :d, :c]} = Process.info(self(), :messages)
    end

    test "a system time jump never fires timers or changes monotonic time" do
      clock = test_clock(system_ms: 1_000_000)
      Clock.send_after(clock, self(), :tick, 10)

      assert :ok = TestClock.jump(clock, -500_000)
      assert Clock.system_time(clock) == 500_000
      assert Clock.monotonic_time(clock) == 0

      TestClock.jump(clock, 3_600_000)
      refute_received :tick
      TestClock.advance(clock, 10)
      assert_received :tick
    end

    test "cancel_timer returns the time left and stops delivery" do
      clock = test_clock()
      ref = Clock.send_after(clock, self(), :never, 100)
      TestClock.advance(clock, 40)
      assert Clock.cancel_timer(clock, ref) == 60
      assert Clock.cancel_timer(clock, ref) == false
      TestClock.advance(clock, 100)
      refute_received :never
    end

    test "a zero delay sends at once" do
      clock = test_clock()
      ref = Clock.send_after(clock, self(), :now, 0)
      assert_received :now
      assert Clock.cancel_timer(clock, ref) == false
    end

    test "timers to a registered name are delivered, unknown names are dropped" do
      clock = test_clock()
      name = :"ab_observe_clock_#{System.unique_integer([:positive])}"
      Process.register(self(), name)
      Clock.send_after(clock, name, :named, 5)
      Clock.send_after(clock, :ab_observe_nobody_here, :lost, 5)
      TestClock.advance(clock, 5)
      assert_received :named
    end

    test "sleep blocks the caller until the clock is advanced" do
      clock = test_clock()
      task = Task.async(fn -> Clock.sleep(clock, 1_000) end)

      assert :ok = TestClock.await_pending(clock, 1)
      TestClock.advance(clock, 999)
      assert Task.yield(task, 0) == nil
      TestClock.advance(clock, 1)
      assert Task.await(task) == :ok
      assert :ok = Clock.sleep(clock, 0)
    end

    test "await_pending times out when nothing is scheduled" do
      {TestClock, server} = clock = test_clock()
      assert {:error, :timeout} = TestClock.await_pending(clock, 1, 0)
      for _ <- 1..10, do: assert({:error, :timeout} = TestClock.await_pending(clock, 1, 1))
      assert Enum.empty?(:sys.get_state(server, 1_000).waiters)
    end

    test "a killed sleeper does not satisfy a wait for the next worker" do
      clock = test_clock()
      tasks = start_supervised!(Task.Supervisor)
      first = Task.Supervisor.async_nolink(tasks, fn -> Clock.sleep(clock, 60_000) end)
      assert :ok = TestClock.await_pending(clock, 1)
      assert Task.shutdown(first, :brutal_kill) == nil
      assert TestClock.pending(clock) == 0
      assert {:error, :timeout} = TestClock.await_pending(clock, 1, 10)

      second = Task.Supervisor.async_nolink(tasks, fn -> Clock.sleep(clock, 60_000) end)
      assert :ok = TestClock.await_pending(clock, 1)
      assert :ok = TestClock.advance(clock, 60_000)
      assert Task.await(second, 1_000) == :ok
    end

    test "a killed await_pending caller is removed without advancing the clock" do
      {TestClock, server} = clock = test_clock()
      tasks = start_supervised!(Task.Supervisor)

      waiter =
        Task.Supervisor.async_nolink(tasks, fn -> TestClock.await_pending(clock, 1, 5_000) end)

      assert eventually(fn -> map_size(:sys.get_state(server, 1_000).waiters) == 1 end)
      assert Task.shutdown(waiter, :brutal_kill) == nil
      assert eventually(fn -> Enum.empty?(:sys.get_state(server, 1_000).waiters) end)
    end

    test "invalid destinations and delays are rejected before they can corrupt timers" do
      {TestClock, server} = clock = test_clock()
      Clock.send_after(clock, self(), :valid_timer, 10)

      assert_raise FunctionClauseError, fn ->
        apply(Clock, :send_after, [clock, "bad", :msg, 10])
      end

      assert_raise FunctionClauseError, fn ->
        apply(TestClock, :send_after, [server, "bad", :msg, 10])
      end

      assert_raise FunctionClauseError, fn -> TestClock.send_after(server, self(), :msg, -5) end
      assert_raise FunctionClauseError, fn -> TestClock.sleep(server, -5) end
      assert TestClock.pending(clock) == 1
      assert :ok = TestClock.advance(clock, 10)
      assert_received :valid_timer
    end

    test "accepts a name and rejects unknown options" do
      name = :"ab_observe_named_clock_#{System.unique_integer([:positive])}"
      start_supervised!({TestClock, name: name})
      assert TestClock.pending(name) == 0
      assert_raise ArgumentError, fn -> TestClock.start_link(bogus: 1) end
    end
  end

  defp eventually(fun, attempts \\ 500)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      receive do
      after
        1 -> eventually(fun, attempts - 1)
      end
    end
  end

  property "advance fires exactly the timers whose deadline has passed" do
    check all(
            delays <- list_of(integer(0..100), max_length: 20),
            step <- integer(0..120)
          ) do
      {:ok, server} = TestClock.start_link()
      clock = TestClock.clock(server)
      indexed = Enum.with_index(delays)
      for {ms, i} <- indexed, do: Clock.send_after(clock, self(), {:t, i}, ms)
      TestClock.advance(clock, step)

      fired = for {ms, i} <- indexed, ms <= step, do: {:t, i}
      for message <- fired, do: assert_received(^message)
      refute_received {:t, _}
      assert TestClock.pending(clock) == Enum.count(delays, &(&1 > step))
      GenServer.stop(server)
    end
  end
end
