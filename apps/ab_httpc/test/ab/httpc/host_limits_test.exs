defmodule AB.HTTPC.HostLimitsTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.HTTPC.{HostLimits, Supervisor}
  alias AB.Observe.{Clock, Fault}

  defp client_name(tag), do: :"httpc_hl_#{tag}_#{System.unique_integer([:positive])}"

  defp start_limits_env(tag, sup_opts) do
    clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: {:clock, tag})
    clock = Clock.Test.clock(clock_pid)
    client = client_name(tag)

    start_supervised!({Supervisor, Keyword.merge([name: client, clock: clock], sup_opts)})
    {:ok, config} = Supervisor.fetch_config(client)
    %{client: client, config: config, clock: clock}
  end

  defp acquire(env, host, wait_ms \\ 0, opts \\ []) do
    HostLimits.acquire_concurrency(
      env.config.host_limits_server,
      host,
      self(),
      wait_ms,
      Keyword.put_new(opts, :clock, env.clock)
    )
  end

  describe "per-host concurrency limits (B9, B10, W1, W8)" do
    test "enforces max_concurrency per host and isolates distinct hosts" do
      env =
        start_limits_env(:max_conc,
          max_concurrency_per_host: 2,
          host_limits: %{"tight.test:443" => [max_concurrency: 1]}
        )

      server = env.config.host_limits_server
      tables = env.config.tables

      assert {:ok, l1} = acquire(env, "a.test:443", 0)
      assert {:ok, l2} = acquire(env, "a.test:443", 0)

      assert {:error, :concurrency_limit_exceeded} = acquire(env, "a.test:443", 0)

      assert 2 == HostLimits.in_flight(tables, "a.test:443")

      # Independent host has its own limit.
      assert {:ok, t1} = acquire(env, "tight.test:443", 0)

      assert {:error, :concurrency_limit_exceeded} = acquire(env, "tight.test:443", 0)

      :ok = HostLimits.release_concurrency(server, l1)
      assert 1 == HostLimits.in_flight(tables, "a.test:443")
      assert {:ok, l3} = acquire(env, "a.test:443", 0)

      :ok = HostLimits.release_concurrency(server, l2)
      :ok = HostLimits.release_concurrency(server, l3)
      :ok = HostLimits.release_concurrency(server, t1)
      assert 0 == HostLimits.in_flight(tables, "a.test:443")
      assert 0 == HostLimits.in_flight(tables, "tight.test:443")
    end

    test "reclaims concurrency lease when owner process crashes (W1, B9)" do
      env = start_limits_env(:owner_crash, max_concurrency_per_host: 1)
      server = env.config.host_limits_server
      tables = env.config.tables
      test_pid = self()

      {:ok, holder} =
        Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
          {:ok, _lease} = acquire(env, "host.test:443", 0)
          send(test_pid, {:acquired, self()})

          receive do
            :stop -> :ok
          after
            5_000 -> :ok
          end
        end)

      assert_receive {:acquired, ^holder}
      assert 1 == HostLimits.in_flight(tables, "host.test:443")

      assert {:error, :concurrency_limit_exceeded} = acquire(env, "host.test:443", 0)

      mon = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^mon, :process, ^holder, :killed}

      # Re-acquiring succeeds once HostLimits processes DOWN.
      assert {:ok, lease} = acquire_until_free(env, "host.test:443", 50)
      assert 1 == HostLimits.in_flight(tables, "host.test:443")
      :ok = HostLimits.release_concurrency(server, lease)
      assert 0 == HostLimits.in_flight(tables, "host.test:443")
    end

    test "queues waiters up to max_waiters and times out via injectable clock (B10)" do
      env =
        start_limits_env(:waiters,
          max_concurrency_per_host: 1,
          max_waiters_per_host: 1
        )

      server = env.config.host_limits_server
      assert {:ok, holder} = acquire(env, "w.test:443", 0)

      before_w1 = Clock.Test.pending(env.clock)

      waiter1 =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          acquire(env, "w.test:443", 1_000)
        end)

      assert :ok = Clock.Test.await_pending(env.clock, before_w1 + 1)

      # Queue is now full (max_waiters_per_host: 1).
      assert {:error, :concurrency_queue_full} = acquire(env, "w.test:443", 1_000)

      # Advance clock so waiter1 times out deterministically.
      :ok = Clock.Test.advance(env.clock, 1_000)
      assert {:error, :concurrency_wait_timeout} = Task.await(waiter1, 5_000)

      # Next waiter wakes immediately when holder releases.
      before_w2 = Clock.Test.pending(env.clock)

      waiter2 =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          {:ok, lease} = acquire(env, "w.test:443", 5_000)
          :ok = HostLimits.release_concurrency(server, lease)
          :got_slot
        end)

      assert :ok = Clock.Test.await_pending(env.clock, before_w2 + 1)
      :ok = HostLimits.release_concurrency(server, holder)
      assert :got_slot == Task.await(waiter2, 5_000)
      assert 0 == HostLimits.in_flight(env.config.tables, "w.test:443")
    end

    test "suspended HostLimits resumed after deadline returns timeout and recovers full capacity" do
      env =
        start_limits_env(:suspended_deadline,
          max_concurrency_per_host: 1,
          max_waiters_per_host: 2
        )

      server = env.config.host_limits_server
      tables = env.config.tables
      pid = Process.whereis(server)

      # 1. Acquire arrives while coordinator is suspended; clock advances past deadline before resume.
      :sys.suspend(pid)

      expired_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          acquire(env, "susp.test:443", 0, deadline_ms: 100)
        end)

      assert :ok = await_mailbox_len(pid, 1, 2_000)
      :ok = Clock.Test.advance(env.clock, 150)
      :sys.resume(pid)

      assert {:error, :timeout} == Task.await(expired_task, 5_000)
      assert 0 == HostLimits.in_flight(tables, "susp.test:443")

      # Full capacity is immediately available after resume.
      assert {:ok, holder} = acquire(env, "susp.test:443", 0, deadline_ms: 500)
      assert 1 == HostLimits.in_flight(tables, "susp.test:443")

      # 2. Queued waiter whose deadline expires while coordinator is suspended never gets a permit.
      before_waiter = Clock.Test.pending(env.clock)

      waiter_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          acquire(env, "susp.test:443", 200, deadline_ms: 350)
        end)

      assert :ok = Clock.Test.await_pending(env.clock, before_waiter + 1)
      :sys.suspend(pid)
      :ok = Clock.Test.advance(env.clock, 250)
      :sys.resume(pid)

      :ok = HostLimits.release_concurrency(server, holder, tables)
      assert {:error, :timeout} == Task.await(waiter_task, 5_000)
      assert 0 == HostLimits.in_flight(tables, "susp.test:443")

      assert {:ok, fresh} = acquire(env, "susp.test:443", 0, deadline_ms: 1_000)
      :ok = HostLimits.release_concurrency(server, fresh, tables)
      assert 0 == HostLimits.in_flight(tables, "susp.test:443")
    end

    test "cancels timed-out acquire on suspended HostLimits even when server clock has not reached deadline" do
      base_ms = System.monotonic_time(:millisecond)
      clock_pid = start_supervised!({Clock.Test, monotonic_ms: base_ms - 10_000}, id: :cancel_clk)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:cancel_stranded)

      start_supervised!({Supervisor, name: client, clock: clock, max_concurrency_per_host: 1})

      {:ok, cfg} = Supervisor.fetch_config(client)
      server = cfg.host_limits_server
      tables = cfg.tables
      pid = Process.whereis(server)

      :sys.suspend(pid)

      # Caller times out in 50 ms of real time while server's injected clock is still
      # 10 s behind deadline_ms; cancellation must prevent stranding the permit.
      assert {:error, :timeout} ==
               HostLimits.acquire_concurrency(
                 server,
                 "cancel.test:443",
                 self(),
                 0,
                 clock: Clock.system(),
                 deadline_ms: System.monotonic_time(:millisecond) + 50
               )

      :sys.resume(pid)
      assert :ok == HostLimits.sweep_idle(server)
      assert 0 == HostLimits.in_flight(tables, "cancel.test:443")

      assert {:ok, lease} =
               HostLimits.acquire_concurrency(
                 server,
                 "cancel.test:443",
                 self(),
                 0,
                 clock: clock,
                 deadline_ms: base_ms + 5_000
               )

      :ok = HostLimits.release_concurrency(server, lease, tables)
      assert 0 == HostLimits.in_flight(tables, "cancel.test:443")
    end

    test "rejects configurations where max_concurrency exceeds Finch pool capacity" do
      assert_raise ArgumentError, ~r/cannot exceed Finch pool capacity/, fn ->
        Supervisor.start_link(
          name: client_name(:bad_cap_default),
          pool_size: 1,
          pool_count: 1,
          max_concurrency_per_host: 2
        )
      end

      assert_raise ArgumentError, ~r/cannot exceed Finch pool capacity/, fn ->
        Supervisor.start_link(
          name: client_name(:bad_cap_host),
          pool_size: 1,
          pool_count: 1,
          max_concurrency_per_host: 1,
          host_limits: %{"a.test:443" => [max_concurrency: 2]}
        )
      end

      assert_raise ArgumentError, ~r/only 1 is supported/, fn ->
        Supervisor.start_link(
          name: client_name(:bad_pool_count),
          pool_size: 4,
          pool_count: 2,
          max_concurrency_per_host: 2
        )
      end
    end

    test "reconciles ETS leases and atomic counters when HostLimits restarts (W1, B3)" do
      env = start_limits_env(:server_restart, max_concurrency_per_host: 2)
      server = env.config.host_limits_server
      tables = env.config.tables

      assert {:ok, live_lease} = acquire(env, "r.test:443", 0)
      assert 1 == HostLimits.in_flight(tables, "r.test:443")

      old_pid = Process.whereis(server)
      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}

      new_pid = await_registered(server, old_pid, 200)
      assert is_pid(new_pid) and new_pid != old_pid
      assert 1 == HostLimits.in_flight(tables, "r.test:443")

      :ok = HostLimits.release_concurrency(server, live_lease)
      assert 0 == HostLimits.in_flight(tables, "r.test:443")
    end

    test "evicts zero-count host entries on release, handles dead coordinator release, and catches unavailable server" do
      env = start_limits_env(:evict_and_dead, max_concurrency_per_host: 1)
      server = env.config.host_limits_server
      tables = env.config.tables

      assert {:ok, lease} = acquire(env, "evict.test:443", 0)
      assert 1 == HostLimits.in_flight(tables, "evict.test:443")

      # Releasing via direct ETS fallback works even if coordinator is suspended/down.
      pid = Process.whereis(server)
      mon = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^pid, :killed}

      :ok = HostLimits.release_concurrency(server, lease, tables)
      new_pid = await_registered(server, pid, 200)
      assert is_pid(new_pid) and new_pid != pid
      assert 0 == HostLimits.in_flight(tables, "evict.test:443")
      assert [] == :ets.lookup(tables.counts, "evict.test:443")

      assert {:error, :host_limits_unavailable} =
               HostLimits.acquire_concurrency(:nonexistent_hl_server, "a.test:443", self(), 0)
    end

    test "release timeout on stalled coordinator does not double-decrement when coordinator resumes" do
      env = start_limits_env(:stall_release, max_concurrency_per_host: 2)
      server = env.config.host_limits_server
      tables = env.config.tables

      assert {:ok, l1} = acquire(env, "stall.test:443", 0)
      assert {:ok, l2} = acquire(env, "stall.test:443", 0)
      assert 2 == HostLimits.in_flight(tables, "stall.test:443")

      pid = Process.whereis(server)
      :sys.suspend(pid)
      assert :ok == HostLimits.release_concurrency(server, l1, tables, 40)
      :sys.resume(pid)
      assert :ok == HostLimits.sweep_idle(server)

      assert 1 == HostLimits.in_flight(tables, "stall.test:443")
      assert {:ok, l3} = acquire(env, "stall.test:443", 0)

      assert {:error, :concurrency_limit_exceeded} = acquire(env, "stall.test:443", 0)

      :ok = HostLimits.release_concurrency(server, l2, tables)
      :ok = HostLimits.release_concurrency(server, l3, tables)
      assert 0 == HostLimits.in_flight(tables, "stall.test:443")
    end

    test "release fallback racing with replacement reconciliation does not strand a permit" do
      env = start_limits_env(:restart_race, max_concurrency_per_host: 1)
      server = env.config.host_limits_server
      tables = env.config.tables
      test_pid = self()

      assert {:ok, l1} = acquire(env, "race.test:443", 0)

      rebuild_ref =
        Fault.inject(
          [:ab_httpc, :host_limits, :rebuild_after_snapshot],
          {:apply,
           fn _meta ->
             mon = Process.monitor(test_pid)
             send(test_pid, {:rebuild_paused, self()})

             receive do
               :resume_rebuild -> :ok
               {:DOWN, ^mon, :process, ^test_pid, _} -> :ok
             after
               5_000 -> :ok
             end

             Process.demonitor(mon, [:flush])
             :ok
           end},
          scope: :global,
          times: 1,
          when: fn meta -> meta[:server] == server end
        )

      fallback_ref =
        Fault.inject(
          [:ab_httpc, :host_limits, :before_fallback_delete],
          {:apply,
           fn _meta ->
             mon = Process.monitor(test_pid)
             send(test_pid, {:fallback_paused, self()})

             receive do
               :resume_fallback -> :ok
               {:DOWN, ^mon, :process, ^test_pid, _} -> :ok
             after
               5_000 -> :ok
             end

             Process.demonitor(mon, [:flush])
             :ok
           end},
          scope: :global,
          times: 1,
          when: fn meta -> meta[:server] == server end
        )

      on_exit(fn ->
        Fault.clear(rebuild_ref)
        Fault.clear(fallback_ref)
      end)

      old_pid = Process.whereis(server)
      :sys.suspend(old_pid)

      rel_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          HostLimits.release_concurrency(server, l1, tables, 5_000)
        end)

      assert :ok = await_mailbox_len(old_pid, 1, 2_000)
      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 2_000

      assert_receive {:rebuild_paused, new_pid}, 2_000
      assert_receive {:fallback_paused, task_pid}, 2_000

      # Fallback deletes from ETS after the replacement coordinator already snapshotted l1.
      send(task_pid, :resume_fallback)
      assert :ok = await_lease_deleted(tables.leases, l1, 2_000)

      send(new_pid, :resume_rebuild)
      assert :ok == Task.await(rel_task, 5_000)

      assert 0 == HostLimits.in_flight(tables, "race.test:443")
      assert {:ok, l2} = acquire(env, "race.test:443", 0)
      :ok = HostLimits.release_concurrency(server, l2, tables)
      assert 0 == HostLimits.in_flight(tables, "race.test:443")
    end
  end

  describe "ETS/atomics token bucket rate limiter (W4, W7)" do
    test "fractional rate refill at 1999/s does not lose remainder tokens and sweeps idle buckets" do
      env =
        start_limits_env(:fractional,
          default_rate_limit: %{rate_per_second: 1_999, burst: 2}
        )

      tables = env.config.tables
      cfg = env.config

      assert :ok == HostLimits.take_token(tables, cfg, "frac.test:443")
      assert :ok == HostLimits.take_token(tables, cfg, "frac.test:443")
      assert {:error, {:rate_limited, 1}} = HostLimits.take_token(tables, cfg, "frac.test:443")

      # Advance 1ms at 1999/s -> 1.999 tokens -> 1 token granted immediately without drift.
      :ok = Clock.Test.advance(env.clock, 1)
      assert :ok == HostLimits.take_token(tables, cfg, "frac.test:443")

      # Idle sweep removes untouched bucket automatically via the configured clock.
      :ok = Clock.Test.advance(env.clock, 360_000)
      # Synchronize via a cheap GenServer call.
      {:ok, l} = acquire(env, "sync.test:443", 0)

      :ok = HostLimits.release_concurrency(cfg.host_limits_server, l, tables)
      assert [] == :ets.lookup(tables.buckets, "frac.test:443")
    end

    test "enforces burst and refills deterministically on monotonic clock" do
      env =
        start_limits_env(:bucket,
          default_rate_limit: %{rate_per_second: 2, burst: 2}
        )

      tables = env.config.tables
      cfg = env.config

      assert :ok == HostLimits.take_token(tables, cfg, "rate.test:443")
      assert :ok == HostLimits.take_token(tables, cfg, "rate.test:443")

      assert {:error, {:rate_limited, wait_ms}} =
               HostLimits.take_token(tables, cfg, "rate.test:443")

      assert wait_ms == 500

      # Partial refill (250 ms = 0.5 tokens) is not enough yet.
      :ok = Clock.Test.advance(env.clock, 250)
      assert {:error, {:rate_limited, 250}} = HostLimits.take_token(tables, cfg, "rate.test:443")

      # System clock jump must NOT refill tokens (W7).
      :ok = Clock.Test.jump(env.clock, 60_000)
      assert {:error, {:rate_limited, 250}} = HostLimits.take_token(tables, cfg, "rate.test:443")

      # Advancing another 250 ms completes 1 token.
      :ok = Clock.Test.advance(env.clock, 250)
      assert :ok == HostLimits.take_token(tables, cfg, "rate.test:443")
    end

    test "penalize/4 enforces Retry-After window across callers" do
      env = start_limits_env(:penalize, default_rate_limit: nil)
      tables = env.config.tables
      cfg = env.config

      assert :ok == HostLimits.take_token(tables, cfg, "p.test:443")
      :ok = HostLimits.penalize(tables, cfg, "p.test:443", 3_000)

      assert {:error, {:rate_limited, 3_000}} = HostLimits.take_token(tables, cfg, "p.test:443")

      :ok = Clock.Test.advance(env.clock, 1_200)
      assert {:error, {:rate_limited, 1_800}} = HostLimits.take_token(tables, cfg, "p.test:443")

      :ok = Clock.Test.advance(env.clock, 1_800)
      assert :ok == HostLimits.take_token(tables, cfg, "p.test:443")
    end

    test "bucket eviction never loses a concurrent token debit or newly applied cooldown" do
      env =
        start_limits_env(:evict_race,
          default_rate_limit: %{rate_per_second: 1, burst: 1},
          host_limits: %{"pen-race.test:443" => [rate_limit: nil]}
        )

      server = env.config.host_limits_server
      tables = env.config.tables
      cfg = env.config

      # 1. Live token debit during idle sweep must survive.
      assert :ok == HostLimits.take_token(tables, cfg, "take-race.test:443")

      take_fault =
        Fault.inject(
          [:ab_httpc, :host_limits, :before_bucket_evict],
          {:apply,
           fn _meta ->
             assert :ok == HostLimits.take_token(tables, cfg, "take-race.test:443")
             :ok
           end},
          scope: :global,
          times: 1,
          when: fn meta -> meta[:server] == server and meta[:host] == "take-race.test:443" end
        )

      on_exit(fn -> Fault.clear(take_fault) end)
      :ok = Clock.Test.advance(env.clock, 400_000)
      assert :ok == HostLimits.sweep_idle(server)

      assert {:error, {:rate_limited, wait_ms}} =
               HostLimits.take_token(tables, cfg, "take-race.test:443")

      assert wait_ms > 0

      # 2. Newly applied Retry-After cooldown during idle sweep must survive.
      :ok = HostLimits.penalize(tables, cfg, "pen-race.test:443", 1_000)

      pen_fault =
        Fault.inject(
          [:ab_httpc, :host_limits, :before_bucket_evict],
          {:apply,
           fn _meta ->
             :ok = HostLimits.penalize(tables, cfg, "pen-race.test:443", 60_000)
             :ok
           end},
          scope: :global,
          times: 1,
          when: fn meta -> meta[:server] == server and meta[:host] == "pen-race.test:443" end
        )

      on_exit(fn -> Fault.clear(pen_fault) end)
      :ok = Clock.Test.advance(env.clock, 400_000)
      assert :ok == HostLimits.sweep_idle(server)

      assert {:error, {:rate_limited, 60_000}} =
               HostLimits.take_token(tables, cfg, "pen-race.test:443")
    end

    test "fractional rate refill preserves remainder credit under sustained 1ms load" do
      env =
        start_limits_env(:sustained_frac,
          default_rate_limit: %{rate_per_second: 1_009, burst: 10}
        )

      tables = env.config.tables
      cfg = env.config
      host = "sustained.test:443"

      for _ <- 1..10 do
        assert :ok == HostLimits.take_token(tables, cfg, host)
      end

      assert {:error, {:rate_limited, 1}} = HostLimits.take_token(tables, cfg, host)

      for _ <- 1..1_000 do
        :ok = Clock.Test.advance(env.clock, 1)
        assert :ok == HostLimits.take_token(tables, cfg, host)
      end

      # Over 1,000 ms at 1,009/s, 9 extra tokens must have accumulated beyond 1/ms.
      for _ <- 1..9 do
        assert :ok == HostLimits.take_token(tables, cfg, host)
      end

      assert {:error, {:rate_limited, 1}} = HostLimits.take_token(tables, cfg, host)
    end
  end

  defp acquire_until_free(env, host, attempts) when attempts > 0 do
    case acquire(env, host, 0) do
      {:ok, lease} ->
        {:ok, lease}

      {:error, :concurrency_limit_exceeded} ->
        receive do
        after
          5 -> acquire_until_free(env, host, attempts - 1)
        end
    end
  end

  defp acquire_until_free(_env, _host, 0), do: {:error, :still_locked}

  defp await_registered(name, old_pid, attempts) when attempts > 0 do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        if server_ready?(pid) do
          pid
        else
          receive do
          after
            5 -> await_registered(name, old_pid, attempts - 1)
          end
        end

      _ ->
        receive do
        after
          5 -> await_registered(name, old_pid, attempts - 1)
        end
    end
  end

  defp await_registered(_name, _old_pid, 0), do: nil

  defp server_ready?(pid) do
    _ = :sys.get_state(pid, 200)
    true
  catch
    :exit, _ -> false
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

  defp await_lease_deleted(leases_table, lease_ref, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_lease_deleted(leases_table, lease_ref, deadline)
  end

  defp do_await_lease_deleted(leases_table, lease_ref, deadline) do
    if :ets.lookup(leases_table, lease_ref) == [] do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_lease_deleted(leases_table, lease_ref, deadline)
        end
      end
    end
  end
end
