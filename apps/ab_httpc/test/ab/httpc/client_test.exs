defmodule AB.HTTPC.ClientTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.Data.JSON

  alias AB.HTTPC.{
    CircuitBreaker,
    Error,
    HostLimits,
    Response,
    Supervisor,
    Telemetry,
    TestCerts,
    TestServer
  }

  alias AB.Observe.{Clock, Fault, Log, Weather}
  alias AB.Observe.Telemetry.Collector

  defp client_name(tag), do: :"httpc_client_#{tag}_#{System.unique_integer([:positive])}"

  defp start_http_server(handler) do
    server = start_supervised!({TestServer, scheme: :http, handler: handler})
    {server, TestServer.info(server)}
  end

  defp start_https_server(certs, handler) do
    server =
      start_supervised!(
        {TestServer, scheme: :https, ssl_opts: certs.server_ssl_opts, handler: handler}
      )

    {server, TestServer.info(server)}
  end

  describe "request/2 and JSON integration" do
    test "encodes JSON request body and decodes JSON response via AB.Data.JSON" do
      {_server, info} =
        start_http_server(fn req ->
          assert req.method == "POST"
          assert req.path == "/v1/echo"
          assert req.headers["content-type"] == "application/json"
          {:ok, payload} = JSON.decode_object(req.body)
          reply = JSON.encode!(%{"echo" => payload, "ok" => true})
          {:response, 200, [{"content-type", "application/json"}], reply}
        end)

      client = client_name(:json)
      start_supervised!({Supervisor, name: client})

      assert {:ok, %Response{status: 200, attempts: 1} = resp} =
               AB.HTTPC.post(info.url <> "/v1/echo",
                 client: client,
                 json: %{"model" => "test", "tokens" => 128}
               )

      assert Response.ok?(resp)
      assert Response.get_header_value(resp, "Content-Type") == "application/json"

      assert {:ok, %{"echo" => %{"model" => "test", "tokens" => 128}, "ok" => true}} =
               Response.json_object(resp)
    end

    test "returns non-200 responses with status, headers, and body intact" do
      {_server, info} =
        start_http_server(fn req ->
          case req.path do
            "/400" ->
              {:response, 400, [{"content-type", "application/json"}], ~s({"error":"bad"})}

            "/401" ->
              {:response, 401, [], "unauthorized"}

            "/404" ->
              {:response, 404, [], "not found"}

            "/429" ->
              {:response, 429, [{"retry-after", "3"}], "slow down"}

            "/500" ->
              {:response, 500, [], "server boom"}
          end
        end)

      client = client_name(:non200)
      start_supervised!({Supervisor, name: client, retry: [mode: :never]})

      for {path, status, expected_body, expected_content_type} <- [
            {"/400", 400, ~s({"error":"bad"}), "application/json"},
            {"/401", 401, "unauthorized", nil},
            {"/404", 404, "not found", nil},
            {"/500", 500, "server boom", nil},
            {"/429", 429, "slow down", nil}
          ] do
        assert {:ok, %Response{status: ^status, body: ^expected_body} = resp} =
                 AB.HTTPC.get(info.url <> path, client: client)

        refute Response.ok?(resp)

        if expected_content_type do
          assert Response.get_header_value(resp, "content-type") == expected_content_type
        end

        if status == 429 do
          assert 3_000 == Response.retry_after_ms(resp)
        end
      end

      # Subsequent request respects the Retry-After host penalty recorded from 429.
      assert {:error, %Error{type: :rate_limited, retry_after_ms: wait_ms}} =
               AB.HTTPC.get(info.url <> "/400", client: client)

      assert wait_ms > 0
    end

    test "rejects malformed URLs, header smuggling, and conflicting body options (W9)" do
      client = client_name(:invalid)
      start_supervised!({Supervisor, name: client})

      assert {:error, %Error{type: :invalid_request}} =
               AB.HTTPC.get("ftp://example.test/file", client: client)

      assert {:error, %Error{type: :invalid_request}} =
               AB.HTTPC.get("https://example.test/bad\r\npath", client: client)

      assert {:error, %Error{type: :invalid_request}} =
               AB.HTTPC.get("https://example.test/ok",
                 client: client,
                 headers: [{"x-bad", "a\r\nb"}]
               )

      assert {:error, %Error{type: :invalid_request}} =
               AB.HTTPC.post("https://example.test/ok",
                 client: client,
                 body: "raw",
                 json: %{"a" => 1}
               )

      for bad_port_url <- [
            "http://localhost:abc/",
            "http://localhost:/",
            "http://[::1]:abc/",
            "http://localhost:+80/"
          ] do
        assert {:error, %Error{type: :invalid_request, reason: {:invalid_url, :invalid_port}}} =
                 AB.HTTPC.post(bad_port_url, client: client, body: "nope")
      end

      assert {:error, %Error{type: :invalid_request}} =
               AB.HTTPC.get("https://example.test/ok", client: :nonexistent_httpc_client)
    end

    test "enforces max_response_bytes bound on oversized responses (W9)" do
      {_server, info} =
        start_http_server(fn _req ->
          {:response, 200, [], String.duplicate("x", 2_048)}
        end)

      client = client_name(:max_bytes)
      start_supervised!({Supervisor, name: client, max_response_bytes: 128})

      assert {:error, %Error{type: :response_too_large, status: 200}} =
               AB.HTTPC.get(info.url <> "/big", client: client)
    end
  end

  describe "retries and billable POST safety (W3, W4)" do
    test "automatically retries idempotent GET honoring Retry-After via test clock" do
      {server, info} =
        start_http_server(fn req ->
          case req.count do
            1 -> {:response, 503, [{"retry-after", "2"}], "busy"}
            2 -> :close_immediately
            3 -> {:response, 200, [], "recovered"}
          end
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :retry_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:retry_get)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         circuit_breaker: [failure_threshold: 10],
         retry: [max_retries: 3, base_delay_ms: 250, jitter: & &1]}
      )

      test_pid = self()
      retry_handler_id = {:retry_get_test, make_ref()}

      :ok =
        :telemetry.attach(
          retry_handler_id,
          [:ab, :httpc, :request, :retry],
          fn _event, %{attempt: attempt}, meta, _cfg ->
            if meta[:host] == info.host_key, do: send(test_pid, {:retry_scheduled, attempt})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(retry_handler_id) end)

      task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/flaky", client: client)
        end)

      # Retry 1 sleeps for Retry-After: 2s.
      assert_receive {:retry_scheduled, 1}, 2_000
      assert :ok = Clock.Test.await_pending(clock, 3)
      :ok = Clock.Test.advance(clock, 2_000)

      # Retry 2 after :close_immediately sleeps for exponential backoff (attempt 2 = 500 ms).
      assert_receive {:retry_scheduled, 2}, 2_000
      assert :ok = Clock.Test.await_pending(clock, 3)
      :ok = Clock.Test.advance(clock, 500)

      assert {:ok, %Response{status: 200, body: "recovered", attempts: 3}} =
               Task.await(task, 5_000)

      assert 3 == TestServer.request_count(server)
    end

    test "never automatically retries an interrupted billable POST" do
      {server, info} =
        start_http_server(fn _req ->
          :close_immediately
        end)

      client = client_name(:no_retry_post)

      start_supervised!(
        {Supervisor, name: client, retry: [max_retries: 3, base_delay_ms: 10, jitter: & &1]}
      )

      assert {:error, %Error{type: :transport, attempts: 1}} =
               AB.HTTPC.post(info.url <> "/v1/messages",
                 client: client,
                 json: %{"prompt" => "billable"},
                 max_retries: 3
               )

      assert 1 == TestServer.request_count(server)
    end

    test "never automatically retries a POST returning 500 without explicit opt-in" do
      {server, info} =
        start_http_server(fn _req ->
          {:response, 500, [], "internal error"}
        end)

      client = client_name(:no_retry_post_500)
      start_supervised!({Supervisor, name: client, retry: [max_retries: 3]})

      assert {:ok, %Response{status: 500, attempts: 1}} =
               AB.HTTPC.post(info.url <> "/v1/messages",
                 client: client,
                 json: %{"prompt" => "billable"}
               )

      assert 1 == TestServer.request_count(server)
    end

    test "retries a POST only when caller explicitly opts in" do
      {server, info} =
        start_http_server(fn req ->
          if req.count == 1 do
            :close_immediately
          else
            {:response, 200, [], "ok-on-retry"}
          end
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :post_opt_in_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:post_opt_in)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         circuit_breaker: [failure_threshold: 5],
         retry: [max_retries: 2, base_delay_ms: 100, jitter: & &1]}
      )

      test_pid = self()
      retry_handler_id = {:post_opt_in_test, make_ref()}

      :ok =
        :telemetry.attach(
          retry_handler_id,
          [:ab, :httpc, :request, :retry],
          fn _event, %{attempt: attempt}, meta, _cfg ->
            if meta[:host] == info.host_key, do: send(test_pid, {:post_retry, attempt})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(retry_handler_id) end)

      task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.post(info.url <> "/idempotent-rpc",
            client: client,
            json: %{"key" => "idem-123"},
            allow_non_idempotent_retry: true
          )
        end)

      assert_receive {:post_retry, 1}, 2_000
      assert :ok = Clock.Test.await_pending(clock, 3)
      :ok = Clock.Test.advance(clock, 100)

      assert {:ok, %Response{status: 200, body: "ok-on-retry", attempts: 2}} =
               Task.await(task, 5_000)

      assert 2 == TestServer.request_count(server)
    end
  end

  describe "circuit breaker, concurrency limits, weather faults, and telemetry" do
    test "opens circuit breaker after consecutive 5xx failures and recovers on probe (W3)" do
      {server, info} =
        start_http_server(fn req ->
          if req.count <= 2 do
            {:response, 503, [], "down"}
          else
            {:response, 200, [], "back-up"}
          end
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :cb_e2e_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:cb_e2e)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         retry: [mode: :never],
         circuit_breaker: [failure_threshold: 2, open_timeout_ms: 4_000]}
      )

      assert {:ok, %Response{status: 503}} = AB.HTTPC.get(info.url <> "/a", client: client)
      assert {:ok, %Response{status: 503}} = AB.HTTPC.get(info.url <> "/a", client: client)
      assert {:ok, :open} == AB.HTTPC.circuit_state(info.url, client: client)

      # Circuit open fails fast without hitting server.
      assert {:error, %Error{type: :circuit_open, retry_after_ms: 4_000}} =
               AB.HTTPC.get(info.url <> "/a", client: client)

      assert 2 == TestServer.request_count(server)

      # Advance past cooldown: probe succeeds and closes circuit.
      :ok = Clock.Test.advance(clock, 4_000)

      assert {:ok, %Response{status: 200, body: "back-up"}} =
               AB.HTTPC.get(info.url <> "/a", client: client)

      assert {:ok, :closed} == AB.HTTPC.circuit_state(info.url, client: client)
      assert 3 == TestServer.request_count(server)
    end

    test "rejects excess concurrent callers per host and releases lease on completion (W8)" do
      test_pid = self()

      {_server, info} =
        start_http_server(fn _req ->
          {:stream, 200, [], [{:await, test_pid, :slot}, {:chunk, "done"}]}
        end)

      client = client_name(:conc_e2e)

      start_supervised!(
        {Supervisor,
         name: client,
         max_concurrency_per_host: 1,
         concurrency_wait_timeout: 0,
         retry: [mode: :never]}
      )

      first =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/slow", client: client)
        end)

      assert_receive {:server_ready, :slot, conn_pid}
      assert {:ok, 1} == AB.HTTPC.in_flight(info.url, client: client)

      assert {:error, %Error{type: :overload, reason: :concurrency_limit_exceeded}} =
               AB.HTTPC.get(info.url <> "/second", client: client)

      send(conn_pid, {:continue, :slot})
      assert {:ok, %Response{status: 200, body: "done"}} = Task.await(first, 5_000)
      assert {:ok, 0} == AB.HTTPC.in_flight(info.url, client: client)
    end

    test "survives injected network loss via AB.Observe.Weather (W3)" do
      {_server, info} = start_http_server(fn _req -> {:response, 200, [], "ok"} end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :weather_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:weather)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         circuit_breaker: [failure_threshold: 10],
         retry: [max_retries: 3, base_delay_ms: 50, jitter: & &1]}
      )

      fault_ref =
        Weather.network_loss([:ab_httpc, :request], reason: :econnrefused, times: 2)

      on_exit(fn -> Fault.clear(fault_ref) end)

      test_pid = self()
      retry_handler_id = {:weather_retry_test, make_ref()}

      :ok =
        :telemetry.attach(
          retry_handler_id,
          [:ab, :httpc, :request, :retry],
          fn _event, %{attempt: attempt}, meta, _cfg ->
            if meta[:host] == info.host_key, do: send(test_pid, {:weather_retry, attempt})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(retry_handler_id) end)

      task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/ok", client: client)
        end)

      assert_receive {:weather_retry, 1}, 2_000
      assert :ok = Clock.Test.await_pending(clock, 3)
      :ok = Clock.Test.advance(clock, 50)
      assert_receive {:weather_retry, 2}, 2_000
      assert :ok = Clock.Test.await_pending(clock, 3)
      :ok = Clock.Test.advance(clock, 100)

      assert {:ok, %Response{status: 200, body: "ok", attempts: 3}} = Task.await(task, 5_000)
    end

    test "emits telemetry with Logger context and never leaks secrets in telemetry or errors (B13)" do
      {_server, info} =
        start_http_server(fn _req ->
          {:response, 200, [{"set-cookie", "session=secret-cookie"}], "ok"}
        end)

      client = client_name(:telemetry)
      start_supervised!({Supervisor, name: client})

      ref =
        Collector.attach(
          Telemetry.events(),
          filter: fn {_name, _m, meta} -> meta[:host] == info.host_key end
        )

      on_exit(fn -> Collector.detach(ref) end)

      secret = "Bearer super-secret-api-token"

      Log.with_context([rung: 6, run: "run-httpc", agent: "agent-1"], fn ->
        assert {:ok, %Response{status: 200}} =
                 AB.HTTPC.post(info.url <> "/secret?token=query-secret",
                   client: client,
                   body: "secret-post-body",
                   headers: [
                     {"authorization", secret},
                     {"x-api-key", "sk-secret-key"}
                   ]
                 )
      end)

      events = Collector.flush(ref)

      assert Enum.any?(events, fn
               {[:ab, :httpc, :request, :start], _,
                %{rung: 6, run: "run-httpc", agent: "agent-1", method: :post}} ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(events, fn
               {[:ab, :httpc, :request, :stop], %{duration: d, bytes: 2, attempts: 1},
                %{outcome: :ok, status: 200, rung: 6}}
               when d >= 0 ->
                 true

               _ ->
                 false
             end)

      inspected = inspect(events)
      refute String.contains?(inspected, "super-secret-api-token")
      refute String.contains?(inspected, "sk-secret-key")
      refute String.contains?(inspected, "query-secret")
      refute String.contains?(inspected, "secret-post-body")

      # Validation errors must never echo raw header values, bad names, or JSON payloads.
      assert {:error,
              %Error{type: :invalid_request, reason: {:invalid_header_value, "authorization"}} =
                bad_hdr_err} =
               AB.HTTPC.get(info.url <> "/ok",
                 client: client,
                 headers: [{"authorization", ["Bearer leak-header-secret"]}]
               )

      refute String.contains?(inspect(bad_hdr_err), "leak-header-secret")
      refute String.contains?(bad_hdr_err.message, "leak-header-secret")

      assert {:error, %Error{type: :invalid_request} = bad_name_err} =
               AB.HTTPC.get(info.url <> "/ok",
                 client: client,
                 headers: [{"bad\r\nname", "secret-val"}]
               )

      refute String.contains?(inspect(bad_name_err), "secret-val")

      assert {:error,
              %Error{type: :invalid_request, reason: {:json_encode_error, :encode_failed}} =
                bad_json_err} =
               AB.HTTPC.post(info.url <> "/ok",
                 client: client,
                 json: {:unsupported, "json-secret-payload"}
               )

      refute String.contains?(inspect(bad_json_err), "json-secret-payload")

      # Error struct also redacts sensitive headers.
      err =
        Error.new(:http_status, {:http_status, 401},
          status: 401,
          headers: %{"set-cookie" => ["session=abc"], "content-type" => ["text/plain"]}
        )

      assert err.headers["set-cookie"] == ["[REDACTED]"]
      assert err.headers["content-type"] == ["text/plain"]

      # Mint.HTTPError credentials never leak into Error reason or message.
      mint_err =
        Error.from_transport(
          %Mint.HTTPError{reason: {:invalid_header, "Bearer mint-secret-token"}},
          info.host_key,
          1
        )

      refute String.contains?(inspect(mint_err), "mint-secret-token")
    end

    test "rejects CTL header values like vertical tab and invalid RFC 9110 header names" do
      client = client_name(:hdr_rfc)
      start_supervised!({Supervisor, name: client})

      for {name, val} <- [{"x-bad", "val\vtab"}, {"x bad", "ok"}, {"x:bad", "ok"}, {"", "ok"}] do
        assert {:error, %Error{type: :invalid_request}} =
                 AB.HTTPC.get("https://example.test/ok", client: client, headers: [{name, val}])
      end
    end

    test "manual redirects enforce cross-origin allowlist, block 307 bodies and downgrades, and check dest breaker" do
      test_pid = self()

      {dest, dest_info} =
        start_http_server(fn req ->
          send(test_pid, {:dest_req, req.method, req.path, req.headers, req.body})
          {:response, 200, [], "landed"}
        end)

      {_src, src_info} =
        start_http_server(fn req ->
          case req.path do
            "/hop" ->
              {:response, 303, [{"location", dest_info.url <> "/final?secret=loc-secret"}], ""}

            "/hop-307" ->
              {:response, 307, [{"location", dest_info.url <> "/final-307"}], ""}

            "/same-307" ->
              {:response, 307, [{"location", "/same-landed"}], ""}

            "/same-landed" ->
              send(test_pid, {:same_req, req.method, req.headers, req.body})
              {:response, 200, [], "same-ok"}

            "/loop" ->
              {:response, 302, [{"location", "/loop"}], ""}

            "/bad-port-redirect" ->
              {:response, 302, [{"location", "http://localhost:abc/target"}], ""}

            "/bad-scheme-rel-port" ->
              {:response, 302, [{"location", "//localhost:abc/target"}], ""}
          end
        end)

      certs = TestCerts.generate(:loopback)

      {_https_src, https_info} =
        start_https_server(certs, fn _req ->
          {:response, 307, [{"location", dest_info.url <> "/downgraded"}], ""}
        end)

      client = client_name(:redirects)

      start_supervised!(
        {Supervisor,
         name: client,
         tls: [cacerts: certs.cacerts],
         retry: [mode: :never],
         circuit_breaker: [failure_threshold: 1, open_timeout_ms: 60_000]}
      )

      ref = Collector.attach(Telemetry.events())
      on_exit(fn -> Collector.detach(ref) end)

      # Cross-origin 303 strips all non-allowlisted headers including custom credential headers.
      assert {:ok, %Response{status: 200, body: "landed"}} =
               AB.HTTPC.post(src_info.url <> "/hop",
                 client: client,
                 redirect: true,
                 body: "payload",
                 headers: [
                   {"authorization", "Bearer top-secret"},
                   {"x-api-key", "sk-top-secret"},
                   {"x-provider-token", "provider-secret"},
                   {"cookie", "sid=123"},
                   {"accept", "application/json"}
                 ]
               )

      assert_receive {:dest_req, "GET", "/final?secret=loc-secret", dest_headers, ""}
      refute Map.has_key?(dest_headers, "authorization")
      refute Map.has_key?(dest_headers, "x-api-key")
      refute Map.has_key?(dest_headers, "x-provider-token")
      refute Map.has_key?(dest_headers, "cookie")
      assert dest_headers["accept"] == "application/json"

      events_str = inspect(Collector.flush(ref))
      refute String.contains?(events_str, "loc-secret")

      # Cross-origin 307 GET strips custom credential headers before contacting destination.
      assert {:ok, %Response{status: 200, body: "landed"}} =
               AB.HTTPC.get(src_info.url <> "/hop-307",
                 client: client,
                 redirect: true,
                 headers: [
                   {"x-provider-token", "provider-secret"},
                   {"accept", "text/plain"}
                 ]
               )

      assert_receive {:dest_req, "GET", "/final-307", get_307_headers, ""}
      refute Map.has_key?(get_307_headers, "x-provider-token")
      assert get_307_headers["accept"] == "text/plain"

      dest_before_blocks = TestServer.request_count(dest)

      # Cross-origin 307 POST with body is refused without contacting destination.
      assert {:error, %Error{type: :redirect, reason: :cross_origin_body_redirect}} =
               AB.HTTPC.post(src_info.url <> "/hop-307",
                 client: client,
                 redirect: true,
                 body: "sensitive-body",
                 headers: [{"x-provider-token", "provider-secret"}]
               )

      # HTTPS-to-HTTP 307 downgrade is refused without sending plaintext body.
      assert {:error, %Error{type: :redirect, reason: :scheme_downgrade}} =
               AB.HTTPC.post(https_info.url <> "/downgrade",
                 client: client,
                 redirect: true,
                 body: "secret-body",
                 headers: [{"x-provider-token", "provider-secret"}]
               )

      assert {:error, %Error{type: :redirect, reason: :scheme_downgrade}} =
               AB.HTTPC.get(https_info.url <> "/downgrade", client: client, redirect: true)

      assert dest_before_blocks == TestServer.request_count(dest)

      # Same-origin 307 POST preserves method, body, and custom headers.
      assert {:ok, %Response{status: 200, body: "same-ok"}} =
               AB.HTTPC.post(src_info.url <> "/same-307",
                 client: client,
                 redirect: true,
                 body: "same-body",
                 headers: [{"x-provider-token", "keep-same-origin"}]
               )

      assert_receive {:same_req, "POST", same_headers, "same-body"}
      assert same_headers["x-provider-token"] == "keep-same-origin"

      # Redirect loop is bounded.
      assert {:error, %Error{type: :redirect, reason: :too_many_redirects}} =
               AB.HTTPC.get(src_info.url <> "/loop", client: client, redirect: true)

      # Malformed Location ports are rejected cleanly without raising.
      assert {:error, %Error{type: :redirect, reason: {:invalid_redirect, :invalid_location}}} =
               AB.HTTPC.get(src_info.url <> "/bad-port-redirect", client: client, redirect: true)

      assert {:error, %Error{type: :redirect, reason: {:invalid_redirect, :invalid_location}}} =
               AB.HTTPC.get(src_info.url <> "/bad-scheme-rel-port",
                 client: client,
                 redirect: true
               )

      # Open destination circuit breaker blocks redirect hop.
      {:ok, cfg} = Supervisor.fetch_config(client)
      {:ok, dest_cb} = CircuitBreaker.ensure_started(cfg, dest_info.host_key)
      {:ok, :pass} = CircuitBreaker.allow(dest_cb)
      :ok = CircuitBreaker.record_failure(dest_cb)

      assert {:error, %Error{type: :circuit_open}} =
               AB.HTTPC.get(src_info.url <> "/hop", client: client, redirect: true)
    end

    test "enforces overall request deadline across suspended HostLimits and final chunk terminator" do
      test_pid = self()

      # 1. Suspended HostLimits resumed after deadline returns tagged timeout, sends nothing, recovers capacity.
      {susp_server, susp_info} =
        start_http_server(fn req ->
          {:response, 200, [], "ok:" <> req.path}
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :deadline_clock)
      clock = Clock.Test.clock(clock_pid)
      clock_client = client_name(:deadline_clock)

      start_supervised!(
        {Supervisor,
         name: clock_client,
         clock: clock,
         max_concurrency_per_host: 1,
         concurrency_wait_timeout: 5_000,
         retry: [mode: :never]}
      )

      {:ok, clock_cfg} = Supervisor.fetch_config(clock_client)
      clock_hl_pid = Process.whereis(clock_cfg.host_limits_server)

      :sys.suspend(clock_hl_pid)

      expired_post =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.post(susp_info.url <> "/billable",
            client: clock_client,
            body: "charge-card",
            request_timeout: 100,
            receive_timeout: 5_000
          )
        end)

      assert :ok = await_mailbox_len(clock_hl_pid, 1, 2_000)
      :ok = Clock.Test.advance(clock, 150)
      :sys.resume(clock_hl_pid)

      assert {:error, %Error{type: :timeout, reason: :timeout}} =
               Task.await(expired_post, 5_000)

      assert 0 == TestServer.request_count(susp_server)
      assert {:ok, 0} == AB.HTTPC.in_flight(susp_info.url, client: clock_client)

      assert {:ok, %Response{status: 200, body: "ok:/after-resume"}} =
               AB.HTTPC.get(susp_info.url <> "/after-resume", client: clock_client)

      assert 1 == TestServer.request_count(susp_server)
      assert {:ok, 0} == AB.HTTPC.in_flight(susp_info.url, client: clock_client)

      # 2. Real-clock suspended HostLimits respects request_timeout without a 30 s floor.
      {real_susp_server, real_susp_info} =
        start_http_server(fn req -> {:response, 200, [], "real:" <> req.path} end)

      real_client = client_name(:deadline_real)

      start_supervised!(
        {Supervisor,
         name: real_client,
         max_concurrency_per_host: 1,
         concurrency_wait_timeout: 5_000,
         retry: [mode: :never]}
      )

      {:ok, real_cfg} = Supervisor.fetch_config(real_client)
      real_hl_pid = Process.whereis(real_cfg.host_limits_server)

      :sys.suspend(real_hl_pid)
      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{type: :timeout, reason: :timeout}} =
               AB.HTTPC.post(real_susp_info.url <> "/billable-real",
                 client: real_client,
                 body: "billable",
                 request_timeout: 80,
                 receive_timeout: 5_000
               )

      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed < 1_500

      :sys.resume(real_hl_pid)
      assert :ok == HostLimits.sweep_idle(real_cfg.host_limits_server)
      assert 0 == TestServer.request_count(real_susp_server)
      assert {:ok, 0} == AB.HTTPC.in_flight(real_susp_info.url, client: real_client)

      assert {:ok, %Response{status: 200, body: "real:/recovered"}} =
               AB.HTTPC.get(real_susp_info.url <> "/recovered", client: real_client)

      # 3. Slow final chunk terminator respects request_timeout on real clock and test clock.
      {_term_server, term_info} =
        start_http_server(fn req ->
          tag = if req.path == "/real-term", do: :real_term, else: :clock_term
          {:stream, 200, [], [{:chunk, "part1"}, {:await, test_pid, tag}, :done]}
        end)

      t1 = System.monotonic_time(:millisecond)

      assert {:error, %Error{type: :timeout, reason: :timeout}} =
               AB.HTTPC.get(term_info.url <> "/real-term",
                 client: real_client,
                 request_timeout: 120,
                 receive_timeout: 5_000
               )

      term_elapsed = System.monotonic_time(:millisecond) - t1
      assert term_elapsed < 1_500
      assert_receive {:server_ready, :real_term, real_term_conn}, 2_000
      send(real_term_conn, {:drop, :real_term})

      # Even if the final "0\r\n\r\n" arrives after deadline without more body data, fail timeout.
      term_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(term_info.url <> "/clock-term",
            client: clock_client,
            request_timeout: 100,
            receive_timeout: 5_000
          )
        end)

      assert_receive {:server_ready, :clock_term, clock_term_conn}, 2_000
      :ok = Clock.Test.advance(clock, 150)
      send(clock_term_conn, {:continue, :clock_term})

      assert {:error, %Error{type: :timeout, reason: :timeout}} =
               Task.await(term_task, 5_000)

      assert {:ok, 0} == AB.HTTPC.in_flight(term_info.url, client: real_client)
      assert {:ok, 0} == AB.HTTPC.in_flight(term_info.url, client: clock_client)
    end

    test "queued request re-checks host Retry-After penalty after slot opens" do
      test_pid = self()

      {server, info} =
        start_http_server(fn req ->
          if req.count == 1 do
            {:stream, 429, [{"retry-after", "120"}],
             [{:await, test_pid, :first_429}, {:chunk, String.duplicate("x", 512)}]}
          else
            {:response, 200, [], "should-not-hit"}
          end
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :queue_recheck_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:queue_recheck)

      start_supervised!(
        {Supervisor,
         name: client,
         clock: clock,
         max_concurrency_per_host: 1,
         concurrency_wait_timeout: 5_000,
         max_response_bytes: 64,
         retry: [mode: :never]}
      )

      first =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/first", client: client)
        end)

      assert_receive {:server_ready, :first_429, conn_pid}
      before_second = Clock.Test.pending(clock)

      second =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/second", client: client)
        end)

      # Deterministically verify second caller is queued before releasing first.
      assert :ok = Clock.Test.await_pending(clock, before_second + 1)
      send(conn_pid, {:continue, :first_429})

      # Even though 429 body exceeds max_response_bytes, full 120s Retry-After penalty is recorded.
      assert {:error, %Error{type: :response_too_large, status: 429}} = Task.await(first, 5_000)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: wait_ms}} =
               Task.await(second, 5_000)

      assert wait_ms > 60_000
      assert 1 == TestServer.request_count(server)
    end

    test "records Retry-After on partial dropped 429 and preserves delays above 24 hours" do
      {drop_server, drop_info} =
        start_http_server(fn _req ->
          {:stream, 429, [{"retry-after", "120"}], [{:chunk, "partial"}, :drop]}
        end)

      clock_pid = start_supervised!({Clock.Test, monotonic_ms: 0}, id: :retry_after_clock)
      clock = Clock.Test.clock(clock_pid)
      client = client_name(:partial_429)

      start_supervised!({Supervisor, name: client, clock: clock, retry: [mode: :never]})

      assert {:error, %Error{type: :transport}} =
               AB.HTTPC.get(drop_info.url <> "/drop-429", client: client)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 120_000}} =
               AB.HTTPC.get(drop_info.url <> "/next", client: client)

      assert 1 == TestServer.request_count(drop_server)

      {long_server, long_info} =
        start_http_server(fn _req ->
          {:response, 429, [{"retry-after", "172800"}], "come back in 48 hours"}
        end)

      assert {:ok, %Response{status: 429}} =
               AB.HTTPC.get(long_info.url <> "/long-429", client: client)

      assert {:error, %Error{type: :rate_limited, retry_after_ms: 172_800_000}} =
               AB.HTTPC.get(long_info.url <> "/next", client: client)

      assert 1 == TestServer.request_count(long_server)
    end

    test "survives breaker crash during buffered outcome recording and breaker API calls" do
      test_pid = self()

      {_server, info} =
        start_http_server(fn _req ->
          {:stream, 200, [], [{:await, test_pid, :cb_kill}, {:chunk, "ok"}]}
        end)

      client = client_name(:cb_crash_api)
      start_supervised!({Supervisor, name: client, retry: [mode: :never]})
      {:ok, cfg} = Supervisor.fetch_config(client)
      {:ok, breaker_pid} = CircuitBreaker.ensure_started(cfg, info.host_key)

      req_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.get(info.url <> "/complete", client: client)
        end)

      assert_receive {:server_ready, :cb_kill, conn_pid}, 2_000
      :sys.suspend(breaker_pid)
      send(conn_pid, {:continue, :cb_kill})

      assert :ok = await_mailbox_len(breaker_pid, 1, 2_000)
      mon = Process.monitor(breaker_pid)
      Process.exit(breaker_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^breaker_pid, :killed}, 2_000

      assert {:ok, %Response{status: 200, body: "ok"}} = Task.await(req_task, 5_000)

      # circuit_state/2 and reset_circuit/2 return tagged errors when breaker crashes mid-call.
      api_client = client_name(:cb_api_kill)
      start_supervised!({Supervisor, name: api_client})
      {:ok, api_cfg} = Supervisor.fetch_config(api_client)
      {:ok, api_cb} = CircuitBreaker.ensure_started(api_cfg, "api-crash.test:443")

      :sys.suspend(api_cb)

      state_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.circuit_state("api-crash.test:443", client: api_client)
        end)

      reset_task =
        Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
          AB.HTTPC.reset_circuit("api-crash.test:443", client: api_client)
        end)

      assert :ok = await_mailbox_len(api_cb, 2, 2_000)
      api_mon = Process.monitor(api_cb)
      Process.exit(api_cb, :kill)
      assert_receive {:DOWN, ^api_mon, :process, ^api_cb, :killed}, 2_000

      assert {:error, %Error{type: :overload, reason: {:breaker_unavailable, :killed}}} =
               Task.await(state_task, 5_000)

      assert {:error, %Error{type: :overload, reason: {:breaker_unavailable, :killed}}} =
               Task.await(reset_task, 5_000)
    end

    test "reuses keep-alive sockets in Finch pool and recovers after peer idle drop without failing POST (W7)" do
      test_pid = self()

      {_server, info} =
        start_http_server(fn req ->
          send(test_pid, {:conn_used, req.path, req.conn_id})

          case req.path do
            "/before-drop" ->
              {:keep_alive_then_drop, 200, [], "before-drop", test_pid, :w7_drop}

            other ->
              {:keep_alive, 200, [], "ok:" <> other}
          end
        end)

      client = client_name(:w7_resume)

      start_supervised!(
        {Supervisor,
         name: client,
         pool_size: 1,
         pool_count: 1,
         max_concurrency_per_host: 1,
         conn_max_idle_time: 30_000,
         retry: [mode: :never]}
      )

      {:ok, cfg} = Supervisor.fetch_config(client)

      assert {:ok, %Response{status: 200, body: "ok:/warm1"}} =
               AB.HTTPC.get(info.url <> "/warm1", client: client)

      assert_receive {:conn_used, "/warm1", c1}

      assert {:ok, %Response{status: 200, body: "ok:/warm2"}} =
               AB.HTTPC.get(info.url <> "/warm2", client: client)

      assert_receive {:conn_used, "/warm2", c2}
      assert c1 == c2

      # Simulate peer/NAT dropping an idle pooled socket during sleep.
      assert {:ok, %Response{status: 200, body: "before-drop"}} =
               AB.HTTPC.get(info.url <> "/before-drop", client: client)

      assert_receive {:conn_used, "/before-drop", c3}
      assert_receive {:server_keep_alive_idle, :w7_drop, idle_conn}, 2_000
      assert {:ok, pool_pid} = Finch.find_pool(cfg.finch, Finch.Pool.new(info.url))

      send(idle_conn, {:drop_idle, :w7_drop})
      assert_receive {:idle_dropped, :w7_drop}, 2_000
      assert :ok = await_pool_idle_cleared(pool_pid, 2_000)

      assert {:ok, %Response{status: 200, body: "ok:/after-drop", attempts: 1}} =
               AB.HTTPC.post(info.url <> "/after-drop", client: client, body: "after-nat-drop")

      assert_receive {:conn_used, "/after-drop", c4}
      assert c4 != c3
    end

    test "negotiates Accept-Encoding for compressed: true, decodes multi-member gzip, and caps zip bombs" do
      plain = "hello compressed world"
      gz = :zlib.gzip(plain)
      multi_gz = :zlib.gzip("alpha") <> :zlib.gzip("beta")

      multi_bomb =
        :zlib.gzip(String.duplicate("A", 180)) <> :zlib.gzip(String.duplicate("B", 180))

      bomb = :zlib.gzip(String.duplicate("A", 16_384))

      {_server, info} =
        start_http_server(fn req ->
          wants_gzip? = String.contains?(Map.get(req.headers, "accept-encoding", ""), "gzip")

          case {req.path, wants_gzip?} do
            {"/ok", true} -> {:response, 200, [{"content-encoding", "gzip"}], gz}
            {"/ok", false} -> {:response, 200, [], "uncompressed-fallback"}
            {"/multi", true} -> {:response, 200, [{"content-encoding", "gzip"}], multi_gz}
            {"/multi-bomb", true} -> {:response, 200, [{"content-encoding", "gzip"}], multi_bomb}
            {"/bomb", true} -> {:response, 200, [{"content-encoding", "gzip"}], bomb}
            {"/bomb", false} -> {:response, 200, [], "uncompressed-bomb"}
          end
        end)

      client = client_name(:gzip)

      start_supervised!(
        {Supervisor, name: client, max_response_bytes: 256, retry: [mode: :never]}
      )

      assert {:ok, %Response{status: 200, body: ^plain}} =
               AB.HTTPC.get(info.url <> "/ok", client: client, compressed: true)

      assert {:ok, %Response{status: 200, body: "alphabeta"}} =
               AB.HTTPC.get(info.url <> "/multi", client: client, compressed: true)

      assert {:ok, %Response{status: 200, body: "uncompressed-fallback"}} =
               AB.HTTPC.get(info.url <> "/ok", client: client, compressed: false)

      assert {:error, %Error{type: :response_too_large}} =
               AB.HTTPC.get(info.url <> "/multi-bomb", client: client, compressed: true)

      assert {:error, %Error{type: :response_too_large}} =
               AB.HTTPC.get(info.url <> "/bomb", client: client, compressed: true)
    end

    test "bounds a stalled single-write upload by the request deadline and releases its permit (B8, W4)" do
      test_pid = self()

      {:ok, listen_sock} =
        :gen_tcp.listen(0, [
          :binary,
          active: false,
          reuseaddr: true,
          recbuf: 4_096,
          ip: {127, 0, 0, 1}
        ])

      {:ok, port} = :inet.port(listen_sock)

      {:ok, acceptor} =
        Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
          case :gen_tcp.accept(listen_sock, 5_000) do
            {:ok, peer_sock} ->
              send(test_pid, {:peer_accepted, self()})

              receive do
                :stop_peer -> :ok
              after
                10_000 -> :ok
              end

              :gen_tcp.close(peer_sock)

            {:error, _} ->
              :ok
          end
        end)

      on_exit(fn ->
        send(acceptor, :stop_peer)
        :gen_tcp.close(listen_sock)
      end)

      client = client_name(:upload_deadline)

      start_supervised!(
        {Supervisor,
         name: client,
         max_concurrency_per_host: 1,
         conn_opts: [sndbuf: 8_192],
         send_timeout: 5_000,
         receive_timeout: 5_000,
         request_timeout: 250,
         retry: [mode: :never]}
      )

      url = "http://127.0.0.1:#{port}/stalled-upload"
      large_body = :binary.copy("a", 4 * 1024 * 1024)
      t0 = System.monotonic_time(:millisecond)

      assert {:error, %Error{type: :timeout, reason: :timeout, attempts: 1}} =
               AB.HTTPC.post(url, client: client, body: large_body)

      elapsed = System.monotonic_time(:millisecond) - t0
      assert elapsed < 1_000
      assert {:ok, 0} == AB.HTTPC.in_flight(url, client: client)
      assert_receive {:peer_accepted, ^acceptor}, 1_000
    end

    test "rejects send_timeout outside 1..600_000 ms" do
      for bad <- [0, -1, 600_001, 4_294_967_295, :infinity] do
        assert_raise ArgumentError, ~r/invalid option :send_timeout/, fn ->
          Supervisor.start_link(name: client_name(:bad_send_timeout), send_timeout: bad)
        end
      end
    end
  end

  defp await_pool_idle_cleared(pool_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_pool_idle_cleared(pool_pid, deadline)
  end

  defp do_await_pool_idle_cleared(pool_pid, deadline) do
    if not has_open_mint_conn?(:sys.get_state(pool_pid, 1_000)) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        :timeout
      else
        receive do
        after
          5 -> do_await_pool_idle_cleared(pool_pid, deadline)
        end
      end
    end
  end

  defp has_open_mint_conn?(%Mint.HTTP1{state: :open}), do: true

  defp has_open_mint_conn?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(list) when is_list(list) do
    Enum.any?(list, &has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(map) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> Enum.any?(&has_open_mint_conn?/1)
  end

  defp has_open_mint_conn?(_other), do: false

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
