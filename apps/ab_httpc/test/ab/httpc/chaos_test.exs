defmodule AB.HTTPC.ChaosTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.HTTPC.{CircuitBreaker, Response, Supervisor, TestServer}
  alias AB.Observe.Chaos
  alias AB.Observe.Chaos.Report

  defp client_name(tag), do: :"httpc_chaos_#{tag}_#{System.unique_integer([:positive])}"

  test "supervision tree converges under worker kills with live HTTP load (W1, W8)" do
    server =
      start_supervised!(
        {TestServer, scheme: :http, handler: fn _req -> {:response, 200, [], "ok"} end}
      )

    info = TestServer.info(server)
    client = client_name(:tree)

    sup =
      start_supervised!(
        {Supervisor,
         name: client,
         max_concurrency_per_host: 8,
         retry: [mode: :never],
         max_restarts: 20,
         max_seconds: 5}
      )

    # Warm up the per-host circuit breaker and connection pool before chaos begins.
    assert {:ok, %Response{status: 200}} = AB.HTTPC.get(info.url <> "/warm", client: client)

    load = fn ->
      _ = AB.HTTPC.get(info.url <> "/chaos", client: client, receive_timeout: 2_000)
      :ok
    end

    check = fn ->
      match?({:ok, %Response{status: 200}}, AB.HTTPC.get(info.url <> "/check", client: client))
    end

    # Keep kills <= 3 so OTP Registry (default max_restarts: 3) never trips intensity.
    assert {:ok, %Report{converged?: true, root_alive?: true, intensity_exceeded: []}} =
             Chaos.run(sup, kills: 3, load: load, concurrency: 2, check: check, seed: 606)

    assert {:ok, %Response{status: 200}} = AB.HTTPC.get(info.url <> "/after", client: client)
    assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
  end

  test "breaker supervisor survives repeated kills without losing open state (W1, W3)" do
    client = client_name(:breakers)

    start_supervised!(
      {Supervisor,
       name: client,
       circuit_breaker: [failure_threshold: 1, open_timeout_ms: 60_000],
       max_restarts: 20,
       max_seconds: 5}
    )

    {:ok, config} = Supervisor.fetch_config(client)
    {:ok, breaker} = CircuitBreaker.ensure_started(config, "outage.test:443")
    {:ok, :pass} = CircuitBreaker.allow(breaker)
    :ok = CircuitBreaker.record_failure(breaker)
    assert :open == CircuitBreaker.state(breaker)

    check = fn ->
      match?({:ok, :open}, AB.HTTPC.circuit_state("outage.test:443", client: client))
    end

    assert {:ok, %Report{converged?: true, root_alive?: true, intensity_exceeded: []}} =
             Chaos.run(config.breaker_sup, kills: 8, check: check, seed: 707)

    assert {:ok, :open} == AB.HTTPC.circuit_state("outage.test:443", client: client)
  end

  test "direct kill of Finch supervisor restarts cleanly and serves fresh requests (W1)" do
    server =
      start_supervised!(
        {TestServer, scheme: :http, handler: fn _req -> {:response, 200, [], "ok"} end}
      )

    info = TestServer.info(server)
    client = client_name(:finch_kill)
    sup = start_supervised!({Supervisor, name: client, retry: [mode: :never]})
    {:ok, config} = Supervisor.fetch_config(client)

    assert {:ok, %Response{status: 200}} = AB.HTTPC.get(info.url <> "/before", client: client)

    restarted_names = [
      :"#{config.finch}.Supervisor",
      config.host_limits_server,
      config.breaker_sup,
      config.stream_sup,
      config.stream_reader_sup
    ]

    old_pids = Map.new(restarted_names, fn name -> {name, Process.whereis(name)} end)

    for {_name, pid} <- old_pids do
      assert is_pid(pid)
    end

    old_finch_sup = Map.fetch!(old_pids, :"#{config.finch}.Supervisor")
    mon = Process.monitor(old_finch_sup)
    Process.exit(old_finch_sup, :kill)
    assert_receive {:DOWN, ^mon, :process, ^old_finch_sup, :killed}, 2_000

    for {name, old_pid} <- old_pids do
      new_pid = await_restarted_name(name, old_pid, 2_000)
      assert is_pid(new_pid) and new_pid != old_pid
    end

    assert Process.alive?(sup)

    assert {:ok, %Response{status: 200, body: "ok"}} =
             AB.HTTPC.get(info.url <> "/after-finch-kill", client: client)
  end

  defp await_restarted_name(name, old_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_restarted_name(name, old_pid, deadline)
  end

  defp do_await_restarted_name(name, old_pid, deadline) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          nil
        else
          receive do
          after
            5 -> do_await_restarted_name(name, old_pid, deadline)
          end
        end
    end
  end
end
