defmodule AB.HTTP.ServerTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  import ExUnit.CaptureLog
  import Plug.Conn

  alias AB.HTTP
  alias AB.HTTP.Bind
  alias AB.HTTP.Server
  alias AB.HTTP.Server.ListenersSupervisor
  alias AB.HTTP.Server.Registrar
  alias AB.HTTP.Session
  alias AB.HTTP.TestClient
  alias AB.Observe.Chaos
  alias AB.Observe.Clock
  alias AB.Observe.Fault
  alias AB.Observe.Label
  alias AB.Observe.Telemetry.Collector

  defmodule AppPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      if counter = Keyword.get(opts, :counter) do
        :atomics.add(counter, 1, 1)
      end

      case conn.request_path do
        "/crash" ->
          raise "simulated handler crash"

        _ ->
          session_id =
            case conn.assigns[:ab_http_session] do
              %Session{id: id} -> id
              other -> to_string(other)
            end

          payload = %{
            "ok" => true,
            "host" => conn.assigns.ab_http_host.host,
            "port" => conn.assigns.ab_http_host.effective_port,
            "session_id" => session_id
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, JSON.encode!(payload))
      end
    end
  end

  defp start_server(opts \\ []) do
    counter = Keyword.get_lazy(opts, :counter, fn -> :atomics.new(1, []) end)
    opts = Keyword.delete(opts, :counter)

    server_opts =
      Keyword.merge(
        [
          plug: {AppPlug, counter: counter},
          port: 0,
          num_acceptors: 2,
          sweep_interval_ms: nil
        ],
        opts
      )

    sup = start_supervised!({Server, server_opts}, id: make_ref())
    {:ok, info} = Server.info(sup)
    {sup, info, counter}
  end

  describe "loopback binding enforcement" do
    test "refuses 0.0.0.0, :: and non-loopback addresses before opening any socket" do
      for bad_ip <- [
            {0, 0, 0, 0},
            "0.0.0.0",
            :any,
            {0, 0, 0, 0, 0, 0, 0, 0},
            "::",
            {127, 0, 0, 2},
            "127.0.0.2",
            {192, 168, 1, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}
          ] do
        assert {:error, :non_loopback_ip} = Server.start_link(plug: AppPlug, ip: bad_ip)
        assert {:error, :non_loopback_ip} = HTTP.start_server(plug: AppPlug, ip: bad_ip)
      end

      assert {:error, :non_loopback_ip} =
               Server.start_link(plug: AppPlug, ips: [{127, 0, 0, 1}, {0, 0, 0, 0}])

      assert {:error, :invalid_options} =
               Server.start_link(plug: AppPlug, ip: {127, 0, 0, 1}, ips: [{127, 0, 0, 1}])

      assert {:error, :invalid_port} = Server.start_link(plug: AppPlug, port: 70_000)
      assert {:error, :invalid_options} = Server.start_link(plug: :not_a_plug)
    end
  end

  describe "live wire security failure cases (IPv4 loopback)" do
    test "refuses missing, foreign, duplicate and DNS-rebinding Host headers" do
      {sup, info, counter} = start_server()
      {:ok, token, _session} = Server.issue_token(sup)
      {ip, port} = {info.ip, info.port}

      # HTTP/1.1 without Host header
      assert {:ok, %{status: 400}} =
               TestClient.request(ip, port, host: nil, token: token, version: "HTTP/1.1")

      # HTTP/1.0 without Host header (reaches our HostCheck plug)
      assert {:ok, %{status: 400, body: body}} =
               TestClient.request(ip, port, host: nil, token: token, version: "HTTP/1.0")

      assert %{"error" => "invalid_host"} = JSON.decode!(body)

      # Duplicate Host headers
      raw_dup =
        "GET /ok HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{port}\r\n" <>
          "Host: evil.com:#{port}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, %{status: 400}} = TestClient.raw_request(ip, port, raw_dup)

      # Foreign and DNS-rebinding Host headers
      for foreign <- [
            "evil.com:#{port}",
            "127.0.0.1.evil.com:#{port}",
            "localhost.evil.com:#{port}",
            "sub.localhost:#{port}",
            "localhost.:#{port}",
            "127.0.0.2:#{port}",
            "0.0.0.0:#{port}",
            "[::ffff:127.0.0.1]:#{port}",
            "127.0.0.1:#{if(port == 9999, do: 9998, else: 9999)}",
            "localhost"
          ] do
        assert {:ok, %{status: 403, body: err_body}} =
                 TestClient.request(ip, port, host: foreign, token: token)

        assert %{"error" => "forbidden_host"} = JSON.decode!(err_body)
      end

      assert :atomics.get(counter, 1) == 0
    end

    test "refuses missing, wrong, truncated, malformed, revoked and expired tokens" do
      clock_pid = start_supervised!({Clock.Test, []}, id: make_ref())
      clock = Clock.Test.clock(clock_pid)

      {sup, info, counter} = start_server(clock: clock, session_ttl_ms: 5_000)
      {:ok, token, _session} = Server.issue_token(sup)
      {:ok, revokable, _} = Server.issue_token(sup)
      {ip, port} = {info.ip, info.port}
      host = "127.0.0.1:#{port}"

      # Missing token
      assert {:ok, resp} = TestClient.request(ip, port, host: host, token: nil)
      assert resp.status == 401
      assert TestClient.header(resp, "www-authenticate") =~ "Bearer"
      assert %{"error" => "unauthorized"} = JSON.decode!(resp.body)

      # Wrong and truncated tokens
      truncated = binary_part(token, 0, div(byte_size(token), 2))
      almost = binary_part(token, 0, byte_size(token) - 1)

      for bad <- ["wrong-secret", truncated, almost, token <> "z"] do
        assert {:ok, %{status: 401, body: err}} =
                 TestClient.request(ip, port, host: host, token: bad)

        assert %{"error" => "unauthorized"} = JSON.decode!(err)
      end

      # Malformed Authorization header
      for bad_header <- ["Basic dXNlcjpwYXNz", "Bearer", "Bearer "] do
        assert {:ok, %{status: 401}} =
                 TestClient.request(ip, port,
                   host: host,
                   headers: [{"Authorization", bad_header}]
                 )
      end

      # Revoked token
      assert :ok = Server.revoke_token(sup, revokable)
      assert {:ok, %{status: 401}} = TestClient.request(ip, port, host: host, token: revokable)
      assert :atomics.get(counter, 1) == 0

      # Valid token survives wall-clock jump (W7) and succeeds
      assert :ok = Clock.Test.jump(clock, 3_600_000)
      assert {:ok, %{status: 200}} = TestClient.request(ip, port, host: host, token: token)
      assert :atomics.get(counter, 1) == 1

      # Monotonic expiry revokes access
      assert :ok = Clock.Test.advance(clock, 5_000)
      assert {:ok, %{status: 401}} = TestClient.request(ip, port, host: host, token: token)
      assert :atomics.get(counter, 1) == 1
    end

    test "refuses oversized single header, too many headers, oversized total and long request line" do
      {sup, info, counter} =
        start_server(
          max_header_bytes: 2_048,
          max_header_count: 20,
          max_total_header_bytes: 6_000,
          max_request_line_bytes: 2_048
        )

      {:ok, token, _session} = Server.issue_token(sup)
      {ip, port} = {info.ip, info.port}
      host = "127.0.0.1:#{port}"

      # Single header larger than Bandit's wire max_header_length
      big_single =
        TestClient.request(ip, port,
          host: host,
          token: token,
          headers: [{"X-Oversized", String.duplicate("a", 3_000)}]
        )

      assert rejected_wire?(big_single)

      # Too many headers (> 20)
      many_headers = for i <- 1..25, do: {"X-H-#{i}", "v"}
      too_many = TestClient.request(ip, port, host: host, token: token, headers: many_headers)
      assert rejected_wire?(too_many)

      # Combined headers below Bandit's per-header limit (1000 < 2048) and count
      # limit (10 < 20), caught by AB.HTTP.Plug.HeaderLimits (> 6000 total bytes)
      combined_headers = for i <- 1..8, do: {"X-Chunk-#{i}", String.duplicate("b", 900)}

      assert {:ok, %{status: 431, body: body}} =
               TestClient.request(ip, port,
                 host: host,
                 token: token,
                 headers: combined_headers
               )

      assert %{"error" => "request_header_fields_too_large"} = JSON.decode!(body)

      # Oversized request line (> 2048)
      long_line =
        TestClient.request(ip, port,
          host: host,
          token: token,
          path: "/" <> String.duplicate("p", 3_000)
        )

      assert rejected_wire?(long_line)
      assert :atomics.get(counter, 1) == 0
    end
  end

  describe "IPv6 loopback and dual-stack listeners (W11)" do
    test "serves IPv6 loopback (::1) and refuses foreign or unbracketed IPv6 Host headers" do
      {sup, info, counter} = start_server(ip: Bind.ipv6_loopback())
      {:ok, token, session} = Server.issue_token(sup)
      ip = Bind.ipv6_loopback()
      port = info.port

      assert info.ip == ip
      assert info.url == "http://[::1]:#{port}"

      # Unbracketed ::1, foreign host and missing token are refused over IPv6.
      assert {:ok, %{status: 400}} = TestClient.request(ip, port, host: "::1", token: token)

      assert {:ok, %{status: 403}} =
               TestClient.request(ip, port, host: "evil.com:#{port}", token: token)

      assert {:ok, %{status: 403}} =
               TestClient.request(ip, port, host: "[::ffff:127.0.0.1]:#{port}", token: token)

      assert {:ok, %{status: 401}} =
               TestClient.request(ip, port, host: "[::1]:#{port}", token: nil)

      assert :atomics.get(counter, 1) == 0

      # Valid bracketed IPv6 loopback and localhost succeed.
      assert {:ok, resp} = TestClient.request(ip, port, host: "[::1]:#{port}", token: token)
      assert resp.status == 200
      decoded = JSON.decode!(resp.body)
      assert decoded["host"] == "[::1]"
      assert decoded["port"] == port
      assert decoded["session_id"] == session.id

      assert {:ok, %{status: 200}} =
               TestClient.request(ip, port, host: "localhost:#{port}", token: token)
    end

    test "binds both 127.0.0.1 and ::1 simultaneously with explicit ips option" do
      {sup, info, _counter} = start_server(ips: [Bind.ipv4_loopback(), Bind.ipv6_loopback()])

      {:ok, token, _session} = Server.issue_token(sup)
      assert length(info.listeners) == 2

      for listener <- info.listeners do
        assert {:ok, %{status: 200}} =
                 TestClient.request(listener.ip, listener.port,
                   host: listener.authority,
                   token: token
                 )
      end
    end
  end

  describe "happy path, security headers and secret non-disclosure" do
    test "returns 200 with security headers and never logs or stores plaintext tokens" do
      static_token = HTTP.generate_token()

      ref =
        Collector.attach([
          [:ab, :http, :request, :stop],
          [:ab, :http, :auth, :accepted],
          [:ab, :http, :auth, :rejected]
        ])

      on_exit(fn -> Collector.detach(ref) end)

      {sup, info, _counter} = start_server(token: static_token)
      {ip, port} = {info.ip, info.port}

      # Static token must be hashed before supervisor child specs are stored.
      sup_state = inspect(:sys.get_state(sup), limit: :infinity)
      refute String.contains?(sup_state, static_token)

      logs =
        capture_log(fn ->
          assert {:ok, resp} =
                   TestClient.request(ip, port, host: "localhost:#{port}", token: static_token)

          assert resp.status == 200
          assert TestClient.header(resp, "x-content-type-options") == "nosniff"
          assert TestClient.header(resp, "x-frame-options") == "DENY"
          assert TestClient.header(resp, "referrer-policy") == "no-referrer"
          assert TestClient.header(resp, "cache-control") == "no-store"

          assert {:ok, %{status: 401}} =
                   TestClient.request(ip, port,
                     host: "localhost:#{port}",
                     token: binary_part(static_token, 0, 10)
                   )
        end)

      events_dump = inspect(Collector.flush(ref), limit: :infinity)
      refute String.contains?(logs, static_token)
      refute String.contains?(events_dump, static_token)
    end
  end

  describe "BEAM supervision, timeouts, crashes and chaos (W1, W8, B8)" do
    test "labels every supervised process in the server tree" do
      server_id = "labeled-#{System.unique_integer([:positive])}"
      {sup, _info, _counter} = start_server(id: server_id)

      assert Label.get(sup) == {:ab, :http_server, server_id}

      {:ok, store_ref} = Server.session_store(sup)
      assert Label.get(GenServer.whereis(store_ref)) == {:ab, :http_session_store, server_id}

      registrar_pid = GenServer.whereis(Registrar.via(server_id))
      assert Label.get(registrar_pid) == {:ab, :http_registrar, server_id}

      children = Supervisor.which_children(sup)
      {_, listeners_sup, :supervisor, _} = List.keyfind(children, ListenersSupervisor, 0)
      assert Label.get(listeners_sup) == {:ab, :http_listeners, server_id}
    end

    test "a crashing request handler is isolated and leaves server and sessions intact (W1)" do
      {sup, info, _counter} = start_server()
      {:ok, token, _session} = Server.issue_token(sup)
      {:ok, store_ref} = Server.session_store(sup)
      store_pid_before = GenServer.whereis(store_ref)
      {ip, port} = {info.ip, info.port}
      host = "127.0.0.1:#{port}"

      crash_res = TestClient.request(ip, port, host: host, token: token, path: "/crash")
      assert match?({:ok, %{status: 500}}, crash_res) or match?({:error, _}, crash_res)

      assert Process.alive?(sup)
      assert GenServer.whereis(store_ref) == store_pid_before
      assert {:ok, %{status: 200}} = TestClient.request(ip, port, host: host, token: token)
    end

    test "a SessionStore crash restarts without losing issued session tokens (W1)" do
      {sup, info, _counter} = start_server()
      {:ok, token, _session} = Server.issue_token(sup)
      {:ok, store_ref} = Server.session_store(sup)
      old_pid = GenServer.whereis(store_ref)

      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 1_000

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: token
               )

      new_pid =
        await_restarted_pid(store_ref, old_pid, System.monotonic_time(:millisecond) + 2_000)

      assert is_pid(new_pid) and new_pid != old_pid
      assert {:ok, next_token, _} = Server.issue_token(sup)

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: next_token
               )
    end

    test "a Bandit listener crash restarts with Registrar and preserves tokens (W1)" do
      server_id = "listener-crash-#{System.unique_integer([:positive])}"

      ref =
        Collector.attach([[:ab, :http, :server, :started]],
          filter: fn {_, _, meta} -> meta[:server_id] == server_id end
        )

      on_exit(fn -> Collector.detach(ref) end)

      {sup, _info, _counter} = start_server(id: server_id)
      {:ok, token, _session} = Server.issue_token(sup)
      assert {:ok, _} = Collector.next(ref, 1_000)

      listener_name = {:via, Registry, {AB.HTTP.Registry, {:listener, server_id, 0}}}
      old_listener = GenServer.whereis(listener_name)
      assert is_pid(old_listener)

      mon = Process.monitor(old_listener)
      Process.exit(old_listener, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_listener, :killed}, 1_000

      # Wait for :rest_for_one Registrar restart to record the new listener port.
      assert {:ok, _} = Collector.next(ref, 2_000)

      {:ok, refreshed} = Server.info(sup)

      assert {:ok, %{status: 200}} =
               TestClient.request(refreshed.ip, refreshed.port,
                 host: "127.0.0.1:#{refreshed.port}",
                 token: token
               )
    end

    test "fault injection at listener registration fails cleanly and recovers" do
      server_id = "fault-reg-#{System.unique_integer([:positive])}"

      fault_ref =
        Fault.error_at([:http, :server, :register], :injected_reg_error,
          times: 1,
          scope: :global,
          when: fn meta -> meta[:server_id] == server_id end
        )

      on_exit(fn -> Fault.clear(fault_ref) end)

      assert {:error, _reason} =
               HTTP.start_server(id: server_id, plug: AppPlug, ip: {127, 0, 0, 1}, port: 0)

      assert Fault.hits(fault_ref) == 1

      {sup, info, _counter} = start_server(id: server_id)
      {:ok, token, _} = Server.issue_token(sup)

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: token
               )
    end

    test "converges under Chaos kills with concurrent HTTP load (W1, W8)" do
      {sup, _info, _counter} = start_server()
      {:ok, token, _session} = Server.issue_token(sup)

      load = fn ->
        case Server.info(sup) do
          {:ok, %{ip: ip, port: port}} ->
            TestClient.request(ip, port, host: "127.0.0.1:#{port}", token: token, timeout: 1_000)

          _ ->
            :restarting
        end
      end

      check = fn ->
        case Server.info(sup) do
          {:ok, %{ip: ip, port: port}} ->
            match?(
              {:ok, %{status: 200}},
              TestClient.request(ip, port,
                host: "127.0.0.1:#{port}",
                token: token,
                timeout: 1_000
              )
            )

          _ ->
            false
        end
      end

      assert {:ok, report} =
               Chaos.run(sup,
                 kills: 2,
                 load: load,
                 concurrency: 2,
                 check: check,
                 seed: 14,
                 deadline_ms: 5_000
               )

      assert report.converged?
      assert report.intensity_exceeded == []
    end

    test "handles concurrent burst of authenticated requests (W8)" do
      {sup, info, _counter} = start_server()
      {:ok, token, _session} = Server.issue_token(sup)
      {ip, port} = {info.ip, info.port}
      host = "127.0.0.1:#{port}"

      results =
        1..20
        |> Task.async_stream(
          fn _ -> TestClient.request(ip, port, host: host, token: token) end,
          max_concurrency: 10,
          timeout: 5_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &match?({:ok, {:ok, %{status: 200}}}, &1))
    end

    test "closes stalled incomplete HTTP requests after read_timeout (B8)" do
      {_sup, info, _counter} = start_server(read_timeout: 150)
      partial = "GET /ok HTTP/1.1\r\nHost: 127.0.0.1:#{info.port}\r\n"

      result = TestClient.raw_request(info.ip, info.port, partial, timeout: 2_000)
      assert timed_out_or_closed?(result)
    end

    test "starts and stops dynamically via AB.HTTP facade" do
      assert {:ok, pid} = HTTP.start_server(plug: AppPlug, ip: "127.0.0.1", port: 0)
      on_exit(fn -> if Process.alive?(pid), do: HTTP.stop_server(pid) end)

      assert {:ok, info} = HTTP.server_info(pid)
      assert {:ok, token, _} = HTTP.issue_token(pid)
      assert {:ok, %Session{}} = HTTP.verify_token(pid, token)

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: token
               )

      assert :ok = HTTP.stop_server(pid)
      assert {:error, :not_running} = HTTP.server_info(pid)
    end

    test "never leaks plaintext tokens via Bandit telemetry or Logger even on handler crash" do
      token = HTTP.generate_token()

      bandit_ref =
        Collector.attach([
          [:bandit, :request, :start],
          [:bandit, :request, :stop],
          [:bandit, :request, :exception]
        ])

      on_exit(fn -> Collector.detach(bandit_ref) end)

      {_sup, info, _counter} = start_server(token: token)
      host = "127.0.0.1:#{info.port}"

      logs =
        capture_log(fn ->
          assert {:ok, %{status: 200}} =
                   TestClient.request(info.ip, info.port, host: host, token: token)

          _ = TestClient.request(info.ip, info.port, host: host, token: token, path: "/crash")
        end)

      assert Collector.flush(bandit_ref) == []
      refute String.contains?(logs, token)
    end

    test "child_spec/1 scrubs plaintext tokens even on conflicting or invalid auth options" do
      secret = "super-secret-" <> HTTP.generate_token()

      for bad_opts <- [
            [plug: AppPlug, token: secret, session_store: self()],
            [plug: AppPlug, token: secret, tokens: [secret]],
            [plug: AppPlug, token: secret, token_digests: [AB.HTTP.Token.digest(secret)]],
            [plug: AppPlug, tokens: [secret, 123]]
          ] do
        spec = Server.child_spec(bad_opts)
        refute String.contains?(inspect(spec, limit: :infinity), secret)
        {Server, :start_link, [scrubbed]} = spec.start
        assert {:error, :invalid_options} = Server.validate_options(scrubbed)
      end
    end

    test "rejects absolute-form request-target authority smuggling (W9)" do
      {sup, info, counter} = start_server()
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      smuggled =
        "GET http://evil.com:9999/ok HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, %{status: 403}} = TestClient.raw_request(info.ip, info.port, smuggled)
      assert :atomics.get(counter, 1) == 0

      matching =
        "GET http://#{host}/ok HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, %{status: 200}} = TestClient.raw_request(info.ip, info.port, matching)
    end

    test "enforces max_body_bytes on fixed-length and chunked bodies and does not drain on 401" do
      body_plug = fn conn ->
        case Plug.Conn.read_body(conn) do
          {:ok, body, conn} ->
            conn
            |> Plug.Conn.put_resp_content_type("text/plain")
            |> Plug.Conn.send_resp(200, Integer.to_string(byte_size(body)))

          {:more, _chunk, conn} ->
            Plug.Conn.send_resp(conn, 413, "too large")

          {:error, _reason} ->
            Plug.Conn.send_resp(conn, 400, "bad")
        end
      end

      {sup, info, _counter} = start_server(plug: body_plug, max_body_bytes: 64)
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      # Oversized Content-Length returns 413 immediately without draining the body.
      oversized_cl =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Content-Length: 1000000\r\n\r\n"

      assert {:ok, %{status: 413}} =
               TestClient.raw_request(info.ip, info.port, oversized_cl, timeout: 1_500)

      # Unauthenticated request with large Content-Length returns 401 immediately without waiting for body.
      unauth_cl =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Content-Length: 1000000\r\n\r\n"

      assert {:ok, %{status: 401}} =
               TestClient.raw_request(info.ip, info.port, unauth_cl, timeout: 1_500)

      # Oversized chunked body returns 413.
      chunk_100 = String.duplicate("a", 100)

      oversized_chunked =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Connection: close\r\n\r\n" <>
          "64\r\n" <> chunk_100 <> "\r\n0\r\n\r\n"

      assert {:ok, %{status: 413}} =
               TestClient.raw_request(info.ip, info.port, oversized_chunked, timeout: 1_500)

      # Small body succeeds.
      small_body =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Content-Length: 10\r\n" <>
          "Connection: close\r\n\r\n" <>
          "0123456789"

      assert {:ok, %{status: 200, body: "10"}} =
               TestClient.raw_request(info.ip, info.port, small_body)
    end

    test "enforces total monotonic header_timeout against slowloris byte-by-byte trickle (W8)" do
      {_sup, info, _counter} = start_server(read_timeout: 2_000, header_timeout: 180)
      {:ok, sock} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock) end)

      assert :ok = :gen_tcp.send(sock, "GET /ok HTTP/1.1\r\nHost: 127.0.0.1:#{info.port}\r\n")

      # Trickle one header byte every 40ms (faster than read_timeout, slower than header_timeout).
      closed_or_408? =
        Enum.reduce_while(1..20, false, fn i, _acc ->
          case :gen_tcp.send(sock, "X-S-#{i}: a\r\n") do
            :ok ->
              case :gen_tcp.recv(sock, 0, 40) do
                {:ok, data} ->
                  if String.contains?(data, "408"), do: {:halt, true}, else: {:cont, false}

                {:error, :timeout} ->
                  {:cont, false}

                {:error, _closed} ->
                  {:halt, true}
              end

            {:error, _closed} ->
              {:halt, true}
          end
        end)

      assert closed_or_408?
    end

    test "re-publishes Host port automatically when inner ThousandIsland.Listener crashes (W1)" do
      server_id = "inner-listener-#{System.unique_integer([:positive])}"

      ref =
        Collector.attach([[:ab, :http, :server, :started]],
          filter: fn {_, _, meta} -> meta[:server_id] == server_id end
        )

      on_exit(fn -> Collector.detach(ref) end)

      {sup, info, _counter} = start_server(id: server_id)
      {:ok, token, _} = Server.issue_token(sup)
      assert {:ok, _} = Collector.next(ref, 1_000)

      listener_name = {:via, Registry, {AB.HTTP.Registry, {:listener, server_id, 0}}}
      ti_sup = GenServer.whereis(listener_name)
      assert is_pid(ti_sup)

      {_, inner_listener, _, _} =
        ti_sup
        |> Supervisor.which_children()
        |> Enum.find(fn {id, _pid, _type, _mods} -> id == :listener end)

      mon = Process.monitor(inner_listener)
      Process.exit(inner_listener, :kill)
      assert_receive {:DOWN, ^mon, :process, ^inner_listener, :killed}, 1_000

      # Wait for Registrar's automatic monitor refresh without calling Server.info/1 first.
      assert {:ok, _} = Collector.next(ref, 2_000)
      {:ok, {_ip, new_port}} = ThousandIsland.listener_info(ti_sup)

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, new_port,
                 host: "127.0.0.1:#{new_port}",
                 token: token
               )
    end

    test "managed servers survive an AB.HTTP.Registry crash with sessions intact (W1)" do
      server_id = "registry-survive-#{System.unique_integer([:positive])}"

      assert {:ok, old_pid} =
               HTTP.start_server(id: server_id, plug: AppPlug, ip: "127.0.0.1", port: 0)

      on_exit(fn ->
        _ = HTTP.stop_server(server_id)
      end)

      assert {:ok, token, _session} = HTTP.issue_token(server_id)

      reg_pid = Process.whereis(AB.HTTP.Registry)
      mon = Process.monitor(reg_pid)
      :ok = Supervisor.stop(reg_pid, :shutdown, 5_000)
      assert_receive {:DOWN, ^mon, :process, ^reg_pid, :shutdown}, 1_000

      # Wait for ServerManager to restore the managed server after Registry restarts.
      deadline = System.monotonic_time(:millisecond) + 3_000

      new_pid =
        await_restarted_pid(
          {:via, Registry, {AB.HTTP.Registry, {:server, server_id}}},
          old_pid,
          deadline
        )

      assert is_pid(new_pid) and new_pid != old_pid
      assert {:ok, refreshed} = HTTP.server_info(server_id)

      assert {:ok, %{status: 200}} =
               TestClient.request(refreshed.ip, refreshed.port,
                 host: "127.0.0.1:#{refreshed.port}",
                 token: token
               )
    end

    test "hanging plug init/1 times out cleanly without blocking ServerSupervisor (W8)" do
      defmodule HangingInitPlug do
        @behaviour Plug
        def init(_opts), do: Process.sleep(:infinity)
        def call(conn, _opts), do: conn
      end

      assert {:error, :init_timeout} =
               HTTP.start_server(
                 plug: HangingInitPlug,
                 ip: "127.0.0.1",
                 port: 0,
                 init_timeout: 100
               )

      # ServerSupervisor remains immediately responsive afterwards.
      assert {:ok, pid} = HTTP.start_server(plug: AppPlug, ip: "127.0.0.1", port: 0)
      on_exit(fn -> HTTP.stop_server(pid) end)
      assert {:ok, _info} = HTTP.server_info(pid)
    end

    test "issue_token/2 fits max_token_bytes and rejects incompatible embedded max_token_bytes" do
      assert {:error, :invalid_options} =
               Server.validate_options(plug: AppPlug, max_token_bytes: 10)

      {sup, info, _counter} = start_server(max_token_bytes: 32)
      assert {:ok, token, _session} = Server.issue_token(sup)
      assert byte_size(token) <= 32

      assert {:ok, %{status: 200}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: token
               )

      assert {:error, :invalid_options} = Server.issue_token(sup, byte_length: 32)
    end

    test "never leaks plaintext tokens in ThousandIsland recv telemetry or request exception telemetry" do
      crashing_plug = fn _conn -> raise "downstream boom" end

      ref =
        Collector.attach([
          [:thousand_island, :connection, :recv],
          [:thousand_island, :connection, :async_recv],
          [:ab, :http, :request, :start],
          [:ab, :http, :request, :stop],
          [:ab, :http, :request, :exception]
        ])

      on_exit(fn -> Collector.detach(ref) end)

      {sup, info, _counter} = start_server(plug: crashing_plug)
      {:ok, token, _} = Server.issue_token(sup)

      # Trigger an unhandled exception (wrapped in Plug.Conn.WrapperError by Bandit).
      _ =
        TestClient.request(info.ip, info.port,
          host: "127.0.0.1:#{info.port}",
          token: token,
          path: "/boom"
        )

      events = Collector.flush(ref)
      dump = inspect(events, limit: :infinity)
      refute String.contains?(dump, token)
      assert Enum.any?(events, fn {name, _, _} -> name == [:ab, :http, :request, :exception] end)
    end

    test "preflight compiles plug init/1 once and duplicate start_server preserves existing recovery record" do
      counter = :counters.new(1, [])

      defmodule OnceInitPlug do
        @behaviour Plug

        def init(ctr) do
          :counters.add(ctr, 1, 1)
          if :counters.get(ctr, 1) > 1, do: raise("init/1 invoked more than once")
          ctr
        end

        def call(conn, _ctr), do: Plug.Conn.send_resp(conn, 200, "once")
      end

      server_id = :console_once_test

      assert {:ok, pid1} =
               HTTP.start_server(
                 id: server_id,
                 plug: {OnceInitPlug, counter},
                 ip: "127.0.0.1",
                 port: 0
               )

      on_exit(fn -> _ = HTTP.stop_server(server_id) end)

      assert :counters.get(counter, 1) == 1
      assert {:ok, token, _} = HTTP.issue_token(server_id)

      # Duplicate start_server with the same ID must fail without overwriting recovery state.
      assert {:error, {:already_started, ^pid1}} =
               HTTP.start_server(id: server_id, plug: AppPlug, ip: "127.0.0.1", port: 0)

      # Kill the managed server supervisor; ServerSupervisor restarts it using the preserved OnceInitPlug spec.
      mon = Process.monitor(pid1)
      Process.exit(pid1, :kill)
      assert_receive {:DOWN, ^mon, :process, ^pid1, :killed}, 1_000

      new_pid =
        await_restarted_pid(
          {:via, Registry, {AB.HTTP.Registry, {:server, server_id}}},
          pid1,
          System.monotonic_time(:millisecond) + 3_000
        )

      assert :counters.get(counter, 1) == 1
      assert {:ok, info} = HTTP.server_info(server_id)

      assert {:ok, %{status: 200, body: "once"}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: token
               )

      # stop_server works by non-binary Label.id() after restart.
      assert :ok = HTTP.stop_server(server_id)
      refute Process.alive?(new_pid)
      assert {:error, :not_running} = HTTP.server_info(server_id)
    end

    test "allows exact-limit chunked body, closes unread oversized chunked body, and strips leading blank lines" do
      body_plug = fn conn ->
        case Plug.Conn.read_body(conn, length: 128) do
          {:ok, body, conn} -> Plug.Conn.send_resp(conn, 200, Integer.to_string(byte_size(body)))
          {:more, _partial, conn} -> Plug.Conn.send_resp(conn, 413, "payload too large")
        end
      end

      {sup, info, _counter} = start_server(plug: body_plug, max_body_bytes: 64)
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      # Exact 64-byte chunked body must succeed (not 413 on final 0-length terminator).
      exact_64 = String.duplicate("x", 64)

      exact_chunked =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Connection: close\r\n\r\n" <>
          "40\r\n" <> exact_64 <> "\r\n0\r\n\r\n"

      assert {:ok, %{status: 200, body: "64"}} =
               TestClient.raw_request(info.ip, info.port, exact_chunked, timeout: 1_500)

      # Unauthenticated request with large unread chunked body must reject and close without draining.
      {:ok, sock} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock) end)

      unauth_chunked_head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Transfer-Encoding: chunked\r\n\r\n"

      assert :ok = :gen_tcp.send(sock, unauth_chunked_head)
      assert {:ok, resp} = :gen_tcp.recv(sock, 0, 1_500)
      assert String.contains?(resp, "401")
      assert {:error, :closed} = :gen_tcp.recv(sock, 0, 1_500)

      # Up to 2 leading CRLFs before request line are tolerated per RFC 9112.
      leading_crlf =
        "\r\n\r\nGET /ok HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert {:ok, %{status: 200}} =
               TestClient.raw_request(info.ip, info.port, leading_crlf, timeout: 1_500)
    end

    test "accepts expanded IPv6 loopback Host header and supports WebSocket upgrades" do
      defmodule EchoSocket do
        @behaviour WebSock
        def init(state), do: {:ok, state}
        def handle_in({msg, [opcode: :text]}, state), do: {:push, {:text, msg}, state}
        def handle_info(_msg, state), do: {:ok, state}
      end

      ws_plug = fn conn ->
        if conn.request_path == "/ws" do
          Plug.Conn.upgrade_adapter(conn, :websocket, {EchoSocket, :ok, [timeout: 2_000]})
        else
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      end

      {sup, info, _counter} = start_server(plug: ws_plug)
      {:ok, token, _} = Server.issue_token(sup)

      # Verify expanded IPv6 loopback canonicalization at HTTP layer.
      assert {:ok, %{host: "[::1]", port: 4000}} =
               AB.HTTP.Host.validate("[0:0:0:0:0:0:0:1]:4000", allowed_ports: [4000])

      # Verify WebSocket upgrade succeeds and stays open via Bandit.WebSocket.Handler.
      {:ok, sock} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock) end)

      ws_req =
        "GET /ws HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{info.port}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
          "Sec-WebSocket-Version: 13\r\n\r\n"

      assert :ok = :gen_tcp.send(sock, ws_req)
      assert {:ok, resp} = recv_until(sock, "\r\n\r\n", 1_500)
      assert String.starts_with?(resp, "HTTP/1.1 101")

      # Verify frames after upgrade are routed to EchoSocket, not the HTTP parser.
      assert :ok = :gen_tcp.send(sock, encode_masked_ws_text("hello ws"))
      assert {:ok, frame1} = recv_exact(sock, 2 + byte_size("hello ws"), 1_500)
      assert <<0x81, 8, "hello ws">> = frame1

      assert :ok = :gen_tcp.send(sock, encode_masked_ws_text("second frame"))
      assert {:ok, frame2} = recv_exact(sock, 2 + byte_size("second frame"), 1_500)
      assert <<0x81, 12, "second frame">> = frame2
    end

    test "never emits credentials in ThousandIsland telemetry on bodies or responses" do
      test_pid = self()
      cookie_secret = "set-cookie-" <> HTTP.generate_token()
      send_err_secret = "send-err-cookie-" <> HTTP.generate_token()

      secret_plug = fn conn ->
        case conn.request_path do
          "/upload" ->
            send(test_pid, :reading_body)
            {:ok, body, conn} = Plug.Conn.read_body(conn)

            conn
            |> Plug.Conn.put_resp_cookie("__ab_session", cookie_secret, http_only: true)
            |> Plug.Conn.send_resp(200, "bytes:" <> Integer.to_string(byte_size(body)))

          "/next" ->
            Plug.Conn.send_resp(conn, 200, "next-ok")

          "/send-error" ->
            send(test_pid, {:ready_to_close, self()})

            receive do
              :socket_closed -> :ok
            after
              1_500 -> :ok
            end

            conn =
              conn
              |> Plug.Conn.put_resp_cookie("__ab_session", send_err_secret, http_only: true)
              |> Plug.Conn.send_chunked(200)

            chunk = String.duplicate("z", 65_536)

            Enum.reduce_while(1..8, conn, fn _, acc ->
              case Plug.Conn.chunk(acc, chunk) do
                {:ok, next} -> {:cont, next}
                {:error, _reason} -> {:halt, acc}
              end
            end)
        end
      end

      ref =
        Collector.attach([
          [:thousand_island, :connection, :recv],
          [:thousand_island, :connection, :async_recv],
          [:thousand_island, :connection, :send],
          [:thousand_island, :connection, :send_error]
        ])

      on_exit(fn -> Collector.detach(ref) end)

      {sup, info, _counter} = start_server(plug: secret_plug)
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      {:ok, sock} =
        :gen_tcp.connect(info.ip, info.port, [:binary, active: false, nodelay: true], 1_000)

      on_exit(fn -> :gen_tcp.close(sock) end)

      upload_head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Transfer-Encoding: chunked\r\n\r\n"

      assert :ok = :gen_tcp.send(sock, upload_head)
      assert_receive :reading_body, 1_500

      # Deliver the end of the chunked upload and the next authenticated request
      # in a single TCP write so body read_data reads both together.
      pipelined_tail =
        "5\r\nhello\r\n0\r\n\r\n" <>
          "GET /next HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert :ok = :gen_tcp.send(sock, pipelined_tail)
      assert {:ok, combined_resp} = recv_until_closed(sock, 2_000)
      assert String.contains?(combined_resp, "bytes:5")
      assert String.contains?(combined_resp, cookie_secret)
      assert String.contains?(combined_resp, "next-ok")

      # Trigger a write on a closed socket carrying Set-Cookie to cover :send_error.
      {:ok, sock2} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)

      send_err_req =
        "GET /send-error HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      assert :ok = :gen_tcp.send(sock2, send_err_req)
      assert_receive {:ready_to_close, handler_pid}, 1_500
      mon = Process.monitor(handler_pid)
      :ok = :gen_tcp.close(sock2)
      send(handler_pid, :socket_closed)
      assert_receive {:DOWN, ^mon, :process, ^handler_pid, _reason}, 2_000

      events = Collector.flush(ref)
      assert events == []
      dump = inspect(events, limit: :infinity)
      refute String.contains?(dump, token)
      refute String.contains?(dump, cookie_secret)
      refute String.contains?(dump, send_err_secret)
    end

    test "sanitizes MatchError and FunctionClauseError request exception telemetry over HTTP" do
      defmodule ConnPatternErrorPlug do
        @behaviour Plug
        def init(opts), do: opts

        def call(%Plug.Conn{request_path: "/match"} = conn, _opts) do
          %{assigns: %{missing_assign: _value}} = conn
          conn
        end

        def call(
              %Plug.Conn{request_path: "/clause", assigns: %{missing_assign: _}} = conn,
              _opts
            ) do
          conn
        end
      end

      ref = Collector.attach([[:ab, :http, :request, :exception]])
      on_exit(fn -> Collector.detach(ref) end)

      {sup, info, _counter} =
        start_server(
          plug: ConnPatternErrorPlug,
          token_sources: [:bearer, {:cookie, "__ab_session"}]
        )

      {:ok, token, _} = Server.issue_token(sup)
      cookie_secret = "wire-cookie-" <> HTTP.generate_token()
      host = "127.0.0.1:#{info.port}"

      for path <- ["/match", "/clause"] do
        _ =
          TestClient.request(info.ip, info.port,
            host: host,
            token: token,
            path: path,
            headers: [{"Cookie", "__ab_session=" <> cookie_secret}]
          )
      end

      events = Collector.flush(ref)
      reasons = Enum.map(events, fn {_, _, meta} -> meta.reason end)
      assert MatchError in reasons
      assert FunctionClauseError in reasons

      dump = inspect(events, limit: :infinity)
      refute String.contains?(dump, token)
      refute String.contains?(dump, cookie_secret)
    end

    test "isolates managed server sessions for id: :_, id: :\"$1\", and id: nil" do
      other_id = "iso-other-#{System.unique_integer([:positive])}"

      assert {:ok, _} = HTTP.start_server(id: other_id, plug: AppPlug, ip: "127.0.0.1", port: 0)
      assert {:ok, _} = HTTP.start_server(id: :_, plug: AppPlug, ip: "127.0.0.1", port: 0)
      assert {:ok, _} = HTTP.start_server(id: :"$1", plug: AppPlug, ip: "127.0.0.1", port: 0)
      assert {:ok, _} = HTTP.start_server(id: nil, plug: AppPlug, ip: "127.0.0.1", port: 0)

      on_exit(fn ->
        for id <- [other_id, :_, :"$1", nil], do: _ = HTTP.stop_server(id)
      end)

      assert {:ok, other_info} = HTTP.server_info(other_id)
      assert {:ok, nil_info} = HTTP.server_info(nil)

      assert {:ok, tok_other, _} = HTTP.issue_token(other_id)
      assert {:ok, tok_wild, _} = HTTP.issue_token(:_)
      assert {:ok, tok_var, _} = HTTP.issue_token(:"$1")
      assert {:ok, tok_nil, _} = HTTP.issue_token(nil)

      # Revoking all tokens on :_ and stopping :_ must not touch other servers.
      assert :ok = Server.revoke_all_tokens(:_)
      assert {:error, :invalid_token} = HTTP.verify_token(:_, tok_wild)
      assert {:ok, %Session{}} = HTTP.verify_token(other_id, tok_other)
      assert {:ok, %Session{}} = HTTP.verify_token(:"$1", tok_var)
      assert {:ok, %Session{}} = HTTP.verify_token(nil, tok_nil)

      assert {:ok, _tok_wild2, _} = HTTP.issue_token(:_)
      assert :ok = HTTP.stop_server(:_)
      assert :ok = HTTP.stop_server(:"$1")
      assert {:ok, %Session{}} = HTTP.verify_token(other_id, tok_other)
      assert {:ok, %Session{}} = HTTP.verify_token(nil, tok_nil)

      # Revoking all tokens on id: nil must not wipe other servers' sessions.
      assert :ok = Server.revoke_all_tokens(nil)
      assert {:error, :invalid_token} = HTTP.verify_token(nil, tok_nil)

      assert {:ok, %{status: 200}} =
               TestClient.request(other_info.ip, other_info.port,
                 host: "127.0.0.1:#{other_info.port}",
                 token: tok_other
               )

      # Stopping id: nil must delete its own sessions so a fresh id: nil rejects old tokens.
      assert {:ok, tok_nil_old, _} = HTTP.issue_token(nil)

      assert {:ok, %{status: 200}} =
               TestClient.request(nil_info.ip, nil_info.port,
                 host: "127.0.0.1:#{nil_info.port}",
                 token: tok_nil_old
               )

      assert :ok = HTTP.stop_server(nil)
      assert {:ok, _} = HTTP.start_server(id: nil, plug: AppPlug, ip: "127.0.0.1", port: 0)
      assert {:ok, nil_info2} = HTTP.server_info(nil)
      assert {:error, :invalid_token} = HTTP.verify_token(nil, tok_nil_old)

      assert {:ok, %{status: 401}} =
               TestClient.request(nil_info2.ip, nil_info2.port,
                 host: "127.0.0.1:#{nil_info2.port}",
                 token: tok_nil_old
               )

      assert {:ok, %Session{}} = HTTP.verify_token(other_id, tok_other)
    end

    test "timed-out duplicate start preserves healthy endpoint and leaks no state" do
      healthy_id = "healthy-dup-#{System.unique_integer([:positive])}"
      unused_id = "unused-timeout-#{System.unique_integer([:positive])}"

      assert {:ok, pid1} = HTTP.start_server(id: healthy_id, plug: AppPlug, port: 0)

      on_exit(fn ->
        _ = HTTP.stop_server(healthy_id)
        _ = HTTP.stop_server(unused_id)
      end)

      assert {:ok, info1} = HTTP.server_info(healthy_id)
      assert {:ok, token, _} = HTTP.issue_token(healthy_id)
      before_recent = :sys.get_state(AB.HTTP.ServerManager).recent_starts

      :ok = :sys.suspend(AB.HTTP.ServerManager)

      try do
        assert {:error, :init_timeout} =
                 HTTP.start_server(id: healthy_id, plug: AppPlug, port: 0, init_timeout: 50)

        assert {:error, :init_timeout} =
                 HTTP.start_server(id: unused_id, plug: AppPlug, port: 0, init_timeout: 50)
      after
        :ok = :sys.resume(AB.HTTP.ServerManager)
      end

      # Sync with manager after all queued calls and cancellation casts are processed.
      mgr_state = :sys.get_state(AB.HTTP.ServerManager)
      assert mgr_state.pending_starts == %{}
      assert mgr_state.pending_by_id == %{}
      assert Map.keys(mgr_state.recent_starts) -- Map.keys(before_recent) == []
      refute Enum.any?(mgr_state.recent_starts, fn {_ref, entry} -> entry.id == unused_id end)
      assert mgr_state.pending_restores == %{}
      refute Map.has_key?(mgr_state, :cancelled)

      assert Process.alive?(pid1)
      assert {:ok, ^info1} = HTTP.server_info(healthy_id)

      assert {:ok, %{status: 200}} =
               TestClient.request(info1.ip, info1.port,
                 host: "127.0.0.1:#{info1.port}",
                 token: token
               )

      assert {:ok, _unused_pid} = HTTP.start_server(id: unused_id, plug: AppPlug, port: 0)
    end

    test "stalled Registrar does not block ServerManager or ServerSupervisor (W8)" do
      clock_pid = start_supervised!({Clock.Test, []}, id: make_ref())
      clock = Clock.Test.clock(clock_pid)
      stalled_id = "stalled-reg-#{System.unique_integer([:positive])}"
      other_id = "concurrent-ok-#{System.unique_integer([:positive])}"

      fault_ref =
        Fault.delay_at([:http, :server, :register], clock, 60_000,
          scope: :global,
          when: fn meta -> meta[:server_id] == stalled_id end
        )

      on_exit(fn ->
        Fault.clear(fault_ref)
        _ = HTTP.stop_server(stalled_id)
        _ = HTTP.stop_server(other_id)
      end)

      stalled_task =
        Task.async(fn ->
          HTTP.start_server(id: stalled_id, plug: AppPlug, port: 0, init_timeout: 400)
        end)

      assert :ok = Clock.Test.await_pending(clock, 1, 2_000)

      # While stalled_id is blocked in Registrar, other starts and stops succeed immediately.
      assert {:ok, other_pid} = HTTP.start_server(id: other_id, plug: AppPlug, port: 0)
      assert {:ok, other_info} = HTTP.server_info(other_id)
      assert {:ok, other_token, _} = HTTP.issue_token(other_id)

      assert {:ok, %{status: 200}} =
               TestClient.request(other_info.ip, other_info.port,
                 host: "127.0.0.1:#{other_info.port}",
                 token: other_token
               )

      assert :ok = HTTP.stop_server(other_id)
      refute Process.alive?(other_pid)

      assert {:error, :init_timeout} = Task.await(stalled_task, 3_000)
      assert {:error, :not_running} = HTTP.server_info(stalled_id)
      refute AB.HTTP.StateKeeper.registered?(stalled_id)

      Fault.clear(fault_ref)
      assert {:ok, recovered_pid} = HTTP.start_server(id: stalled_id, plug: AppPlug, port: 0)
      assert Process.alive?(recovered_pid)
    end

    test "stop_server/1 by ID terminates a custom-named managed server" do
      custom_id = "console-custom-#{System.unique_integer([:positive])}"
      custom_name = :ab_http_custom_named_console_test

      assert {:ok, pid} =
               HTTP.start_server(id: custom_id, name: custom_name, plug: AppPlug, port: 0)

      on_exit(fn -> _ = HTTP.stop_server(custom_id) end)

      assert Process.whereis(custom_name) == pid
      assert {:ok, info} = HTTP.server_info(custom_id)
      assert {:ok, ^info} = HTTP.server_info(custom_name)

      mon = Process.monitor(pid)
      assert :ok = HTTP.stop_server(custom_id)
      assert_receive {:DOWN, ^mon, :process, ^pid, _reason}, 1_000

      refute Process.alive?(pid)
      assert Process.whereis(custom_name) == nil
      assert {:error, :not_running} = HTTP.server_info(custom_id)
      assert {:error, _} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 200)
    end

    test "retries transient restore failure after restart and preserves sessions (W1)" do
      server_id = "restore-retry-#{System.unique_integer([:positive])}"
      test_pid = self()

      assert {:ok, old_pid} = HTTP.start_server(id: server_id, plug: AppPlug, port: 0)
      on_exit(fn -> _ = HTTP.stop_server(server_id) end)
      assert {:ok, token, _} = HTTP.issue_token(server_id)

      fault_ref =
        Fault.inject(
          [:http, :server, :restore],
          {:apply,
           fn _meta ->
             send(test_pid, :restore_eaddrinuse)
             {:error, {:shutdown, {:failed_to_start_child, :listener, :eaddrinuse}}}
           end},
          scope: :global,
          when: fn meta -> meta[:server_id] == server_id end
        )

      on_exit(fn -> Fault.clear(fault_ref) end)

      sup_pid = Process.whereis(AB.HTTP.ServerSupervisor)
      mon = Process.monitor(sup_pid)
      :ok = Supervisor.stop(sup_pid, :shutdown, 5_000)
      assert_receive {:DOWN, ^mon, :process, ^sup_pid, :shutdown}, 1_000
      assert_receive :restore_eaddrinuse, 2_000

      # While restore is pending retry, a duplicate start must never return {:already_started, nil}.
      assert {:error, :restore_pending} =
               HTTP.start_server(id: server_id, plug: AppPlug, port: 0)

      Fault.clear(fault_ref)

      new_pid =
        await_restarted_pid(
          {:via, Registry, {AB.HTTP.Registry, {:server, server_id}}},
          old_pid,
          System.monotonic_time(:millisecond) + 3_000
        )

      assert is_pid(new_pid) and new_pid != old_pid
      assert {:ok, refreshed} = HTTP.server_info(server_id)

      assert {:ok, %{status: 200}} =
               TestClient.request(refreshed.ip, refreshed.port,
                 host: "127.0.0.1:#{refreshed.port}",
                 token: token
               )
    end

    test "enforces total monotonic read_timeout on slow chunked uploads (W8, B8)" do
      body_plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        Plug.Conn.send_resp(conn, 200, Integer.to_string(byte_size(body)))
      end

      {sup, info, _counter} =
        start_server(plug: body_plug, read_timeout: 200, max_body_bytes: 4_096)

      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      {:ok, sock} =
        :gen_tcp.connect(info.ip, info.port, [:binary, active: false, nodelay: true], 1_000)

      on_exit(fn -> :gen_tcp.close(sock) end)

      chunked_head =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Transfer-Encoding: chunked\r\n\r\n"

      started_ms = System.monotonic_time(:millisecond)
      assert :ok = :gen_tcp.send(sock, chunked_head)

      closed_or_408? =
        Enum.reduce_while(1..40, false, fn _i, _acc ->
          case :gen_tcp.send(sock, "1\r\na\r\n") do
            :ok ->
              case :gen_tcp.recv(sock, 0, 40) do
                {:ok, data} ->
                  if String.contains?(data, "408"), do: {:halt, true}, else: {:cont, false}

                {:error, :timeout} ->
                  {:cont, false}

                {:error, _closed} ->
                  {:halt, true}
              end

            {:error, _closed} ->
              {:halt, true}
          end
        end)

      elapsed_ms = System.monotonic_time(:millisecond) - started_ms
      assert closed_or_408?
      assert elapsed_ms < 2_500

      # Connection slot is freed and subsequent requests succeed immediately.
      small_post =
        "POST /upload HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Content-Length: 4\r\n" <>
          "Connection: close\r\n\r\n" <>
          "done"

      assert {:ok, %{status: 200, body: "4"}} =
               TestClient.raw_request(info.ip, info.port, small_post)
    end

    test "supports Plug.Conn.inform/3, get_sock_data/1, and get_ssl_data/1 over Bandit wire" do
      inform_plug = fn conn ->
        sock = Plug.Conn.get_sock_data(conn)
        ssl = Plug.Conn.get_ssl_data(conn)
        conn = Plug.Conn.inform(conn, 103, [{"link", "</app.css>; rel=preload"}])
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        payload = %{
          "sock_port" => sock.port,
          "ssl" => ssl,
          "body_bytes" => byte_size(body)
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(payload))
      end

      {sup, info, _counter} = start_server(plug: inform_plug, max_body_bytes: 16)
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      raw_ok =
        "POST /early HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Content-Length: 5\r\n" <>
          "Connection: close\r\n\r\n" <>
          "hello"

      {:ok, sock} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock) end)
      assert :ok = :gen_tcp.send(sock, raw_ok)
      assert {:ok, wire} = recv_until_closed(sock, 2_000)

      assert [inform_head, final_raw] = String.split(wire, "\r\n\r\n", parts: 2)
      assert String.starts_with?(inform_head, "HTTP/1.1 103 Early Hints")
      assert String.contains?(inform_head, "link: </app.css>; rel=preload")

      assert [final_head, final_body] = String.split(final_raw, "\r\n\r\n", parts: 2)
      assert String.starts_with?(final_head, "HTTP/1.1 200 OK")

      decoded = JSON.decode!(final_body)
      assert decoded["sock_port"] == info.port
      assert decoded["ssl"] == nil
      assert decoded["body_bytes"] == 5

      # Oversized chunked body after inform(103) is still capped at max_body_bytes (413).
      oversized =
        "POST /early HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Connection: close\r\n\r\n" <>
          "20\r\n" <> String.duplicate("x", 32) <> "\r\n0\r\n\r\n"

      {:ok, sock2} = :gen_tcp.connect(info.ip, info.port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock2) end)
      assert :ok = :gen_tcp.send(sock2, oversized)
      assert {:ok, wire2} = recv_until_closed(sock2, 2_000)
      assert String.contains?(wire2, "HTTP/1.1 103 Early Hints")
      assert String.contains?(wire2, "HTTP/1.1 413")
    end

    test "rejects more than 2 leading blank lines even when segmented across TCP reads (W9)" do
      {sup, info, counter} = start_server()
      {:ok, token, _} = Server.issue_token(sup)
      host = "127.0.0.1:#{info.port}"

      valid_tail =
        "GET /ok HTTP/1.1\r\n" <>
          "Host: #{host}\r\n" <>
          "Authorization: Bearer #{token}\r\n" <>
          "Connection: close\r\n\r\n"

      # 3 blank lines split across reads must still be rejected with 400.
      {:ok, sock1} =
        :gen_tcp.connect(info.ip, info.port, [:binary, active: false, nodelay: true], 1_000)

      on_exit(fn -> :gen_tcp.close(sock1) end)
      assert :ok = :gen_tcp.send(sock1, "\r\n\r\n")
      assert {:error, :timeout} = :gen_tcp.recv(sock1, 0, 25)
      assert :ok = :gen_tcp.send(sock1, "\r\n" <> valid_tail)
      assert {:ok, raw400} = recv_until_closed(sock1, 1_500)
      assert String.starts_with?(raw400, "HTTP/1.1 400")
      assert :atomics.get(counter, 1) == 0

      # 3 blank lines split byte-by-byte (\r then \n) must also be rejected with 400.
      {:ok, sock2} =
        :gen_tcp.connect(info.ip, info.port, [:binary, active: false, nodelay: true], 1_000)

      on_exit(fn -> :gen_tcp.close(sock2) end)

      for byte <- ["\r", "\n", "\r", "\n", "\r"] do
        assert :ok = :gen_tcp.send(sock2, byte)
        assert {:error, :timeout} = :gen_tcp.recv(sock2, 0, 15)
      end

      assert :ok = :gen_tcp.send(sock2, "\n" <> valid_tail)
      assert {:ok, raw400_split} = recv_until_closed(sock2, 1_500)
      assert String.starts_with?(raw400_split, "HTTP/1.1 400")
      assert :atomics.get(counter, 1) == 0

      # 2 blank lines split across reads remain tolerated per RFC 9112.
      {:ok, sock3} =
        :gen_tcp.connect(info.ip, info.port, [:binary, active: false, nodelay: true], 1_000)

      on_exit(fn -> :gen_tcp.close(sock3) end)
      assert :ok = :gen_tcp.send(sock3, "\r\n")
      assert {:error, :timeout} = :gen_tcp.recv(sock3, 0, 25)
      assert :ok = :gen_tcp.send(sock3, "\r\n" <> valid_tail)
      assert {:ok, raw200} = recv_until_closed(sock3, 1_500)
      assert String.starts_with?(raw200, "HTTP/1.1 200")
      assert :atomics.get(counter, 1) == 1
    end

    test "rejects static tokens over max_token_bytes and caps verify_token/2" do
      long_token = HTTP.generate_token()
      assert byte_size(long_token) == 43

      assert {:error, :invalid_options} =
               Server.validate_options(plug: AppPlug, token: long_token, max_token_bytes: 32)

      assert {:error, :invalid_options} =
               Server.validate_options(
                 plug: AppPlug,
                 tokens: ["short-token", long_token],
                 max_token_bytes: 32
               )

      assert {:error, :invalid_options} =
               Server.start_link(plug: AppPlug, token: long_token, max_token_bytes: 32)

      assert {:error, :invalid_options} =
               HTTP.start_server(plug: AppPlug, token: long_token, max_token_bytes: 32)

      spec = Server.child_spec(plug: AppPlug, token: long_token, max_token_bytes: 32)
      refute String.contains?(inspect(spec, limit: :infinity), long_token)
      {Server, :start_link, [scrubbed]} = spec.start
      assert {:error, :invalid_options} = Server.validate_options(scrubbed)

      # Pre-hashed digests over max_token_bytes fail in both verify_token/2 and HTTP.
      {sup, info, _counter} =
        start_server(token_digests: [AB.HTTP.Token.digest(long_token)], max_token_bytes: 32)

      assert {:error, :invalid_token} = Server.verify_token(sup, long_token)

      assert {:ok, %{status: 401}} =
               TestClient.request(info.ip, info.port,
                 host: "127.0.0.1:#{info.port}",
                 token: long_token
               )
    end
  end

  defp encode_masked_ws_text(payload) when is_binary(payload) and byte_size(payload) <= 125 do
    mask = <<0x37, 0xFA, 0x21, 0x3D>>
    masked = mask_ws_bytes(payload, mask, 0, [])
    <<0x81, 1::1, byte_size(payload)::7, mask::binary, masked::binary>>
  end

  defp mask_ws_bytes(<<>>, _mask, _idx, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp mask_ws_bytes(<<byte, rest::binary>>, mask, idx, acc) do
    mask_byte = :binary.at(mask, rem(idx, 4))
    mask_ws_bytes(rest, mask, idx + 1, [:erlang.bxor(byte, mask_byte) | acc])
  end

  defp recv_until(sock, marker, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_recv_until(sock, marker, <<>>, deadline)
  end

  defp do_recv_until(sock, marker, acc, deadline) do
    if String.contains?(acc, marker) do
      {:ok, acc}
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:error, :timeout}
      else
        case :gen_tcp.recv(sock, 0, remaining) do
          {:ok, chunk} -> do_recv_until(sock, marker, acc <> chunk, deadline)
          {:error, reason} -> {:error, reason}
        end
      end
    end
  end

  defp recv_exact(sock, count, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_recv_exact(sock, count, <<>>, deadline)
  end

  defp do_recv_exact(_sock, count, acc, _deadline) when byte_size(acc) >= count do
    {:ok, binary_part(acc, 0, count)}
  end

  defp do_recv_exact(sock, count, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} -> do_recv_exact(sock, count, acc <> chunk, deadline)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp recv_until_closed(sock, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_recv_until_closed(sock, [], deadline)
  end

  defp do_recv_until_closed(sock, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} ->
          do_recv_until_closed(sock, [chunk | acc], deadline)

        {:error, :closed} ->
          {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

        {:error, :econnreset} when acc != [] ->
          {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp rejected_wire?({:ok, %{status: status}}) when status in [400, 414, 431], do: true

  defp rejected_wire?({:error, reason})
       when reason in [:closed, :closed_without_response, :econnreset] do
    true
  end

  defp rejected_wire?(_other), do: false

  defp timed_out_or_closed?({:ok, %{status: 408}}), do: true

  defp timed_out_or_closed?({:error, reason})
       when reason in [:closed, :closed_without_response, :econnreset] do
    true
  end

  defp timed_out_or_closed?(_other), do: false

  defp await_restarted_pid(name, old_pid, deadline) do
    found =
      try do
        GenServer.whereis(name)
      rescue
        ArgumentError -> nil
      end

    case found do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          receive do
          after
            5 -> await_restarted_pid(name, old_pid, deadline)
          end
        else
          flunk("process did not restart before deadline")
        end
    end
  end
end
