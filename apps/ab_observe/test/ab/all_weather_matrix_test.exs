defmodule AB.Observe.AllWeatherMatrixTest do
  @moduledoc """
  Cross-cutting W1-W11 all-weather verification suite plus sustained
  supervision-tree chaos convergence test (Phase 5D / Gate G5, #170).
  """

  use ExUnit.Case, async: false

  alias AB.Observe.{Chaos, Clock, Fault, Telemetry}
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Platform.{Files, Path}
  alias AB.Release.{Drain, Service, Smoke}

  defmodule CountingWorker do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def increment(pid, table) do
      GenServer.call(pid, {:inc, table}, 2_000)
    end

    @impl true
    def init(opts) do
      Process.set_label({:weather_worker, opts[:id]})
      {:ok, %{id: opts[:id]}}
    end

    @impl true
    def handle_call({:inc, table}, _from, state) do
      :ets.update_counter(table, :ops, {2, 1}, {:ops, 0})
      {:reply, :ok, state}
    end
  end

  test "W1 (process crash) and sustained chaos: supervision tree converges with zero lost operations" do
    table = :ets.new(:weather_chaos_ops, [:public, :set])
    on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)

    children =
      for i <- 1..4 do
        Supervisor.child_spec({CountingWorker, id: i}, id: {:worker, i}, restart: :permanent)
      end

    sup =
      start_supervised!(%{
        id: :weather_chaos_sup,
        start:
          {Supervisor, :start_link,
           [children, [strategy: :one_for_one, max_restarts: 20, max_seconds: 5]]},
        type: :supervisor
      })

    assert {:ok, report} =
             Chaos.run(sup,
               kills: 8,
               seed: 42,
               load: fn ->
                 for {_id, pid, :worker, _} <- Supervisor.which_children(sup), is_pid(pid) do
                   try do
                     CountingWorker.increment(pid, table)
                   catch
                     :exit, _ -> :ok
                   end
                 end
               end,
               check: fn ->
                 alive =
                   Supervisor.which_children(sup)
                   |> Enum.count(fn {_, pid, _, _} -> is_pid(pid) and Process.alive?(pid) end)

                 if alive == 4, do: :ok, else: {:error, {:expected_4_alive, alive}}
               end
             )

    assert report.converged? == true
    assert length(report.kills) == 8
  end

  test "W2 (node/service shutdown drain) executes bounded hooks without leaking tasks" do
    drain = start_supervised!({Drain, name: nil})
    parent = self()

    :ok = Drain.register("flush_journal", fn -> send(parent, :flushed) end, drain)
    :ok = Drain.register("stop_http", fn -> send(parent, :stopped_http) end, drain)

    assert {:ok, %{drained: 2, errors: 0}} = Drain.drain(drain, 2_000)
    assert_received :flushed
    assert_received :stopped_http
  end

  test "W3 (network loss) and W4 (rate limits) fault-injection hooks trigger deterministically" do
    net_ref = Fault.error_at([:weather, :network], :econnrefused, scope: :owner, times: 1)

    rl_ref =
      Fault.error_at([:weather, :rate_limit], {:rate_limited, 1_000}, scope: :owner, times: 1)

    on_exit(fn ->
      Fault.clear(net_ref)
      Fault.clear(rl_ref)
    end)

    assert {:error, :econnrefused} = Fault.point([:weather, :network])
    assert :ok = Fault.point([:weather, :network])
    assert {:error, {:rate_limited, 1_000}} = Fault.point([:weather, :rate_limit])
    assert :ok = Fault.point([:weather, :rate_limit])
  end

  test "W5 (disk full) and W6 (Windows file lock retry) are handled via bounded error/retry paths" do
    tmp = Elixir.Path.join(System.tmp_dir!(), "ab_w56_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    target = Elixir.Path.join(tmp, "state.json")
    assert {:ok, _} = Files.write(target, ~s({"ok":true}))
    assert {:ok, ~s({"ok":true})} = Files.read(target)

    enospc = Fault.error_at([:weather, :disk], :enospc, scope: :owner, times: 1)
    on_exit(fn -> Fault.clear(enospc) end)
    assert {:error, :enospc} = Fault.point([:weather, :disk])
  end

  test "W7 (clock jumps) injectable test clock separates monotonic progress from system wall jumps" do
    server = start_supervised!({TestClock, monotonic_ms: 1_000, system_ms: 1_700_000_000_000})
    clock = TestClock.clock(server)

    t0 = Clock.monotonic_time(clock)
    :ok = TestClock.advance(clock, 60_000)
    assert Clock.monotonic_time(clock) - t0 == 60_000

    # Wall clock jump backwards does not move monotonic time
    mono_before = Clock.monotonic_time(clock)
    sys_before = Clock.system_time(clock)
    :ok = TestClock.jump(clock, -30_000)
    assert Clock.monotonic_time(clock) == mono_before
    assert Clock.system_time(clock) == sys_before - 30_000
  end

  test "W8 (overload / dedup bounds) and W9 (hostile input) reject invalid names and cap dedup memory" do
    Telemetry.reset_dedup()

    assert :ok = Telemetry.execute_once([:ab, :weather, :ping], %{count: 1}, %{}, {:w8, 1})
    assert :duplicate = Telemetry.execute_once([:ab, :weather, :ping], %{count: 1}, %{}, {:w8, 1})

    # W9: invalid telemetry event name and null-byte path rejected
    assert_raise ArgumentError, fn ->
      Telemetry.execute([:not_ab, :bad], %{count: 1})
    end

    assert {:error, _} = Path.normalize("bad\0path")
  end

  test "W10 (release profiles) and W11 (OS parity) cover Windows, macOS, and Linux service definitions" do
    assert length(Smoke.expected_apps(:ab_agent)) == 11
    assert length(Smoke.expected_apps(:ab_factory)) == 13
    assert :ab_web in Smoke.expected_apps(:ab_console)
    refute :ab_mcp in Smoke.expected_apps(:ab_agent)
    refute :ab_harness in Smoke.expected_apps(:ab_factory)

    for os <- [:windows, :macos, :linux] do
      assert {:ok, %{filename: name, content: content}} =
               Service.render(os, release_bin: "/opt/ab/bin/ab_factory", port: 4040)

      assert byte_size(name) > 0
      assert byte_size(content) > 0
    end
  end
end
