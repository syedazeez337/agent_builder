defmodule AB.HTTPC.CircuitBreakerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag capture_log: true

  alias AB.HTTPC.{CircuitBreaker, Supervisor}
  alias AB.Observe.Clock
  alias AB.Observe.Telemetry.Collector

  defp client_name(tag), do: :"httpc_cb_#{tag}_#{System.unique_integer([:positive])}"

  defp start_breaker_env(tag, cb_opts) do
    clock_pid = start_supervised!({Clock.Test, monotonic_ms: 1_000}, id: {:clock, tag})
    clock = Clock.Test.clock(clock_pid)
    client = client_name(tag)

    start_supervised!({Supervisor, name: client, clock: clock, circuit_breaker: cb_opts})
    {:ok, config} = Supervisor.fetch_config(client)
    {:ok, breaker} = CircuitBreaker.ensure_started(config, "api.example.test:443")
    %{client: client, config: config, breaker: breaker, clock: clock}
  end

  test "transitions closed -> open -> half_open -> closed using injectable clock (W3)" do
    env =
      start_breaker_env(:lifecycle,
        failure_threshold: 3,
        failure_window_ms: 10_000,
        open_timeout_ms: 5_000,
        half_open_max_probes: 1,
        half_open_success_threshold: 1
      )

    breaker_events = [
      [:ab, :httpc, :circuit_breaker, :transition],
      [:ab, :httpc, :circuit_breaker, :rejected]
    ]

    ref =
      Collector.attach(
        breaker_events,
        filter: fn {_name, _m, meta} -> meta[:host] == "api.example.test:443" end
      )

    on_exit(fn -> Collector.detach(ref) end)

    assert :closed == CircuitBreaker.state(env.breaker)

    for _ <- 1..3 do
      assert {:ok, :pass} = CircuitBreaker.allow(env.breaker)
      :ok = CircuitBreaker.record_failure(env.breaker)
    end

    assert :open == CircuitBreaker.state(env.breaker)
    assert {:error, {:circuit_open, 5_000}} = CircuitBreaker.allow(env.breaker)

    # Advance past open cooldown: enters half-open and permits a single probe.
    :ok = Clock.Test.advance(env.clock, 5_000)
    assert :half_open == CircuitBreaker.state(env.breaker)

    assert {:ok, probe_ref} = CircuitBreaker.allow(env.breaker)
    assert is_reference(probe_ref)
    assert {:error, {:circuit_half_open, 0}} = CircuitBreaker.allow(env.breaker)

    :ok = CircuitBreaker.record_success(env.breaker, probe_ref)
    assert :closed == CircuitBreaker.state(env.breaker)

    events = Collector.flush(ref)

    transitions =
      for {[:ab, :httpc, :circuit_breaker, :transition], _, %{from: from, to: to}} <- events,
          do: {from, to}

    assert {:closed, :open} in transitions
    assert {:open, :half_open} in transitions
    assert {:half_open, :closed} in transitions
  end

  test "re-opens when a half-open probe fails or its owner process crashes (W1, W3)" do
    env =
      start_breaker_env(:probe_fail,
        failure_threshold: 2,
        open_timeout_ms: 2_000,
        half_open_max_probes: 1
      )

    for _ <- 1..2 do
      {:ok, :pass} = CircuitBreaker.allow(env.breaker)
      :ok = CircuitBreaker.record_failure(env.breaker)
    end

    assert :open == CircuitBreaker.state(env.breaker)

    # First recovery attempt: explicit failure re-opens circuit.
    :ok = Clock.Test.advance(env.clock, 2_000)
    assert {:ok, probe1} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker, probe1)
    assert :open == CircuitBreaker.state(env.breaker)

    # Second recovery attempt: probe owner crashes without reporting outcome.
    :ok = Clock.Test.advance(env.clock, 2_000)
    test_pid = self()

    {:ok, probe_owner} =
      Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
        {:ok, _probe} = CircuitBreaker.allow(env.breaker, self())
        send(test_pid, {:probe_acquired, self()})

        receive do
          :hold -> :ok
        after
          5_000 -> :ok
        end
      end)

    assert_receive {:probe_acquired, ^probe_owner}
    mon = Process.monitor(probe_owner)
    Process.exit(probe_owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^probe_owner, :killed}

    # Wait for the breaker to process DOWN from the killed probe owner.
    assert :open == await_breaker_state(env.breaker, :open, 200)
  end

  test "preserves open state across crash and restart via Supervisor-owned ETS (W1, B3)" do
    env =
      start_breaker_env(:crash_restore,
        failure_threshold: 2,
        open_timeout_ms: 10_000
      )

    for _ <- 1..2 do
      {:ok, :pass} = CircuitBreaker.allow(env.breaker)
      :ok = CircuitBreaker.record_failure(env.breaker)
    end

    assert :open == CircuitBreaker.state(env.breaker)

    old_pid = env.breaker
    mon = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}

    # DynamicSupervisor restarts the permanent breaker; wait for new registration.
    new_pid = await_restarted_breaker(env.config.registry, "api.example.test:443", old_pid, 200)
    assert is_pid(new_pid) and new_pid != old_pid
    assert :open == CircuitBreaker.state(new_pid)
    assert {:error, {:circuit_open, 10_000}} = CircuitBreaker.allow(new_pid)
  end

  test "system wall-clock jumps do not disrupt open cooldowns (W7)" do
    env = start_breaker_env(:clock_jump, failure_threshold: 1, open_timeout_ms: 5_000)

    {:ok, :pass} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker)
    assert :open == CircuitBreaker.state(env.breaker)

    # Jump system clock forward and backward by one hour: monotonic time unchanged.
    :ok = Clock.Test.jump(env.clock, 3_600_000)
    assert {:error, {:circuit_open, 5_000}} = CircuitBreaker.allow(env.breaker)

    :ok = Clock.Test.jump(env.clock, -7_200_000)
    assert {:error, {:circuit_open, 5_000}} = CircuitBreaker.allow(env.breaker)
  end

  test "cancel_probe releases half-open slot without tripping breaker" do
    env = start_breaker_env(:cancel_probe, failure_threshold: 1, open_timeout_ms: 1_000)
    {:ok, :pass} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker)

    :ok = Clock.Test.advance(env.clock, 1_000)
    assert {:ok, probe1} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.cancel_probe(env.breaker, probe1)

    assert :half_open == CircuitBreaker.state(env.breaker)
    assert {:ok, probe2} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_success(env.breaker, probe2)
    assert :closed == CircuitBreaker.state(env.breaker)
  end

  test "ignores stale :pass or unknown probe tokens in half_open and handles dead breaker pid" do
    env = start_breaker_env(:half_open_stale, failure_threshold: 1, open_timeout_ms: 1_000)
    {:ok, :pass} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker)
    :ok = Clock.Test.advance(env.clock, 1_000)
    assert :half_open == CircuitBreaker.state(env.breaker)

    {:ok, real_probe} = CircuitBreaker.allow(env.breaker)
    # Stale :pass and unknown probe refs must neither close nor re-open the breaker.
    :ok = CircuitBreaker.record_success(env.breaker, :pass)
    :ok = CircuitBreaker.record_failure(env.breaker, :pass)
    :ok = CircuitBreaker.record_success(env.breaker, make_ref())
    :ok = CircuitBreaker.record_failure(env.breaker, make_ref())
    assert :half_open == CircuitBreaker.state(env.breaker)

    :ok = CircuitBreaker.record_success(env.breaker, real_probe)
    assert :closed == CircuitBreaker.state(env.breaker)

    # Dead breaker pid returns tagged error instead of crashing caller.
    dead_pid = spawn(fn -> :ok end)
    mon = Process.monitor(dead_pid)
    assert_receive {:DOWN, ^mon, :process, ^dead_pid, _}
    assert {:error, :breaker_unavailable} = CircuitBreaker.allow(dead_pid)
  end

  test "evicts idle closed breaker from ETS and stops normally without supervisor restart" do
    env =
      start_breaker_env(:idle_evict,
        failure_threshold: 2,
        open_timeout_ms: 1_000,
        idle_ttl_ms: 80
      )

    breaker_pid = env.breaker
    mon = Process.monitor(breaker_pid)
    :ok = Clock.Test.advance(env.clock, 1_500)

    host = "api.example.test:443"
    assert_receive {:DOWN, ^mon, :process, ^breaker_pid, :normal}, 2_000
    assert [] == :ets.lookup(env.config.tables.breakers, host)
    assert :ok = await_unregistered(env.config.registry, {:breaker, host}, 1_000)
  end

  test "evicts abandoned half-open breakers after idle_ttl_ms so max_breakers stays available" do
    clock_pid = start_supervised!({Clock.Test, monotonic_ms: 1_000}, id: {:clock, :ho_evict})
    clock = Clock.Test.clock(clock_pid)
    client = client_name(:half_open_evict)

    start_supervised!(
      {Supervisor,
       name: client,
       clock: clock,
       max_breakers: 2,
       circuit_breaker: [failure_threshold: 1, open_timeout_ms: 50, idle_ttl_ms: 80]}
    )

    {:ok, config} = Supervisor.fetch_config(client)
    {:ok, cb1} = CircuitBreaker.ensure_started(config, "dead1.test:443")
    {:ok, cb2} = CircuitBreaker.ensure_started(config, "dead2.test:443")

    {:ok, :pass} = CircuitBreaker.allow(cb1)
    :ok = CircuitBreaker.record_failure(cb1)
    {:ok, :pass} = CircuitBreaker.allow(cb2)
    :ok = CircuitBreaker.record_failure(cb2)

    :ok = Clock.Test.advance(clock, 50)
    assert :half_open == CircuitBreaker.state(cb1)
    assert :half_open == CircuitBreaker.state(cb2)
    assert {:error, :max_children} = CircuitBreaker.ensure_started(config, "healthy.test:443")

    mon1 = Process.monitor(cb1)
    mon2 = Process.monitor(cb2)
    :ok = Clock.Test.advance(clock, 80)
    assert_receive {:DOWN, ^mon1, :process, ^cb1, :normal}, 2_000
    assert_receive {:DOWN, ^mon2, :process, ^cb2, :normal}, 2_000

    assert :ok = await_active_children(config.breaker_sup, 0, 1_000)
    assert [] == :ets.lookup(config.tables.breakers, "dead1.test:443")
    assert [] == :ets.lookup(config.tables.breakers, "dead2.test:443")

    assert {:ok, cb3} = CircuitBreaker.ensure_started(config, "healthy.test:443")
    assert {:ok, :pass} = CircuitBreaker.allow(cb3)
  end

  test "record_success/2, record_failure/2, and cancel_probe/2 survive breaker crash mid-call" do
    env = start_breaker_env(:crash_mid_record, failure_threshold: 1, open_timeout_ms: 1_000)
    {:ok, :pass} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker)
    :ok = Clock.Test.advance(env.clock, 1_000)
    assert {:ok, probe_ref} = CircuitBreaker.allow(env.breaker)

    :sys.suspend(env.breaker)

    t_ok =
      Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
        CircuitBreaker.record_success(env.breaker, probe_ref)
      end)

    t_fail =
      Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
        CircuitBreaker.record_failure(env.breaker, probe_ref)
      end)

    t_cancel =
      Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
        CircuitBreaker.cancel_probe(env.breaker, probe_ref)
      end)

    assert :ok = await_mailbox_len(env.breaker, 3, 2_000)
    mon = Process.monitor(env.breaker)
    Process.exit(env.breaker, :kill)
    assert_receive {:DOWN, ^mon, :process, _, :killed}, 2_000

    assert :ok == Task.await(t_ok, 5_000)
    assert :ok == Task.await(t_fail, 5_000)
    assert :ok == Task.await(t_cancel, 5_000)
  end

  test "timed-out allow/3 on suspended half-open breaker does not strand probe slot" do
    env =
      start_breaker_env(:cancel_allow,
        failure_threshold: 1,
        open_timeout_ms: 1_000,
        half_open_max_probes: 1
      )

    {:ok, :pass} = CircuitBreaker.allow(env.breaker)
    :ok = CircuitBreaker.record_failure(env.breaker)
    :ok = Clock.Test.advance(env.clock, 1_000)
    assert :half_open == CircuitBreaker.state(env.breaker)

    :sys.suspend(env.breaker)
    assert {:error, :breaker_unavailable} = CircuitBreaker.allow(env.breaker, self(), 30)
    :sys.resume(env.breaker)

    # Probe slot must not be stranded after the timed-out caller cancelled its request.
    assert {:ok, probe_ref} = CircuitBreaker.allow(env.breaker)
    assert is_reference(probe_ref)
    assert {:error, {:circuit_half_open, 0}} = CircuitBreaker.allow(env.breaker)
    assert :ok == CircuitBreaker.record_success(env.breaker, probe_ref)
    assert :closed == CircuitBreaker.state(env.breaker)
  end

  property "arbitrary sequences of outcomes and clock advances keep valid states" do
    op_gen =
      StreamData.one_of([
        StreamData.constant(:success),
        StreamData.constant(:failure),
        StreamData.tuple({StreamData.constant(:advance), StreamData.integer(0..3_000)}),
        StreamData.constant(:reset)
      ])

    check all(ops <- StreamData.list_of(op_gen, min_length: 1, max_length: 25), max_runs: 30) do
      tag = System.unique_integer([:positive])
      env = start_breaker_env(tag, failure_threshold: 2, open_timeout_ms: 1_000)

      for op <- ops do
        case op do
          :success ->
            case CircuitBreaker.allow(env.breaker) do
              {:ok, token} -> :ok = CircuitBreaker.record_success(env.breaker, token)
              {:error, _} -> :ok
            end

          :failure ->
            case CircuitBreaker.allow(env.breaker) do
              {:ok, token} -> :ok = CircuitBreaker.record_failure(env.breaker, token)
              {:error, _} -> :ok
            end

          {:advance, ms} ->
            :ok = Clock.Test.advance(env.clock, ms)

          :reset ->
            :ok = CircuitBreaker.reset(env.breaker)
        end

        assert CircuitBreaker.state(env.breaker) in [:closed, :open, :half_open]
      end

      stop_supervised!({Supervisor, env.client})
      stop_supervised!({:clock, tag})
    end
  end

  defp await_restarted_breaker(registry, host, old_pid, attempts) when attempts > 0 do
    case Registry.lookup(registry, {:breaker, host}) do
      [{pid, _}] when pid != old_pid ->
        pid

      _ ->
        receive do
        after
          5 -> await_restarted_breaker(registry, host, old_pid, attempts - 1)
        end
    end
  end

  defp await_restarted_breaker(_registry, _host, _old_pid, 0), do: nil

  defp await_breaker_state(breaker, target, attempts) when attempts > 0 do
    case CircuitBreaker.state(breaker) do
      ^target ->
        target

      _other ->
        receive do
        after
          5 -> await_breaker_state(breaker, target, attempts - 1)
        end
    end
  end

  defp await_breaker_state(breaker, _target, 0), do: CircuitBreaker.state(breaker)

  defp await_unregistered(registry, key, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_unregistered(registry, key, deadline)
  end

  defp do_await_unregistered(registry, key, deadline) do
    if Registry.lookup(registry, key) == [] do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        {:error, Registry.lookup(registry, key)}
      else
        receive do
        after
          5 -> do_await_unregistered(registry, key, deadline)
        end
      end
    end
  end

  defp await_active_children(sup, target, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_active_children(sup, target, deadline)
  end

  defp do_await_active_children(sup, target, deadline) do
    if DynamicSupervisor.count_children(sup).active == target do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_active_children(sup, target, deadline)
        end
      end
    end
  end

  defp await_mailbox_len(pid, min_len, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_mailbox_len(pid, min_len, deadline)
  end

  defp do_await_mailbox_len(pid, min_len, deadline) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= min_len ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          :timeout
        else
          receive do
          after
            5 -> do_await_mailbox_len(pid, min_len, deadline)
          end
        end
    end
  end
end
