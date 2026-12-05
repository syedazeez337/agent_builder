defmodule AB.HTTP.PlugTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias AB.HTTP.Plug.BodyLimit
  alias AB.HTTP.Plug.HeaderLimits
  alias AB.HTTP.Plug.HostCheck
  alias AB.HTTP.Plug.Pipeline
  alias AB.HTTP.Plug.RequireToken
  alias AB.HTTP.Plug.SecurityHeaders
  alias AB.HTTP.Session
  alias AB.HTTP.SessionStore
  alias AB.HTTP.Token
  alias AB.Observe.Clock
  alias AB.Observe.Telemetry.Collector

  defmodule TestEchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      if notify = Keyword.get(opts, :notify), do: send(notify, :downstream_called)

      case conn.request_path do
        "/crash" ->
          raise "downstream boom"

        _ ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, JSON.encode!(%{"ok" => true}))
      end
    end
  end

  describe "HeaderLimits" do
    test "rejects too many headers, oversized single header, oversized total and long URI" do
      ref = Collector.attach([[:ab, :http, :headers, :rejected]])
      on_exit(fn -> Collector.detach(ref) end)

      opts =
        HeaderLimits.init(
          max_header_count: 3,
          max_header_bytes: 32,
          max_total_header_bytes: 60,
          max_request_path_bytes: 20
        )

      many =
        Enum.reduce(1..4, conn(:get, "/ok"), fn i, acc ->
          put_req_header(acc, "x-h#{i}", "v")
        end)

      c1 = HeaderLimits.call(many, opts)
      assert c1.halted
      assert c1.status == 431
      assert %{"error" => "request_header_fields_too_large"} = JSON.decode!(c1.resp_body)

      single_big = put_req_header(conn(:get, "/ok"), "x-big", String.duplicate("a", 30))
      c2 = HeaderLimits.call(single_big, opts)
      assert c2.halted
      assert c2.status == 431

      total_big =
        conn(:get, "/ok")
        |> put_req_header("x-1", String.duplicate("a", 25))
        |> put_req_header("x-2", String.duplicate("b", 25))
        |> put_req_header("x-3", String.duplicate("c", 25))

      c3 = HeaderLimits.call(total_big, opts)
      assert c3.halted
      assert c3.status == 431

      long_uri = conn(:get, "/ok?" <> String.duplicate("q", 25))
      c4 = HeaderLimits.call(long_uri, opts)
      assert c4.halted
      assert c4.status == 414
      assert %{"error" => "uri_too_long"} = JSON.decode!(c4.resp_body)

      reasons =
        ref
        |> Collector.flush()
        |> Enum.map(fn {_name, _meas, meta} -> meta.reason end)

      assert :too_many_headers in reasons
      assert :header_too_large in reasons
      assert :headers_too_large in reasons
      assert :request_target_too_long in reasons
    end

    test "rejects invalid init options" do
      assert_raise ArgumentError, fn -> HeaderLimits.init(max_header_count: 0) end
      assert_raise ArgumentError, fn -> HeaderLimits.init(max_header_bytes: -1) end
      assert_raise ArgumentError, fn -> HeaderLimits.init(unknown: 1) end
    end
  end

  describe "HostCheck" do
    test "refuses missing, duplicate, malformed, oversized, foreign and wrong-port Host" do
      opts = HostCheck.init(allowed_ports: 4000)

      # Missing Host
      missing = HostCheck.call(conn(:get, "/"), opts)
      assert missing.halted
      assert missing.status == 400
      assert %{"error" => "invalid_host"} = JSON.decode!(missing.resp_body)

      # Duplicate Host
      dup = %{
        conn(:get, "/")
        | req_headers: [{"host", "127.0.0.1:4000"}, {"host", "evil.com:4000"}]
      }

      dup_res = HostCheck.call(dup, opts)
      assert dup_res.halted
      assert dup_res.status == 400

      # Malformed Host (unbracketed IPv6, userinfo)
      for bad <- ["::1", "127.0.0.1@evil.com:4000", "localhost:0", String.duplicate("a", 300)] do
        res = conn(:get, "/") |> with_host_header(bad) |> HostCheck.call(opts)
        assert res.halted
        assert res.status == 400
      end

      # Foreign and DNS-rebinding Host
      for foreign <- [
            "evil.com:4000",
            "127.0.0.1.evil.com:4000",
            "localhost.evil.com:4000",
            "sub.localhost:4000",
            "127.0.0.2:4000",
            "0.0.0.0:4000",
            "[::ffff:127.0.0.1]:4000",
            "127.0.0.1:9999",
            "localhost"
          ] do
        res = conn(:get, "/") |> with_host_header(foreign) |> HostCheck.call(opts)
        assert res.halted
        assert res.status == 403
        assert %{"error" => "forbidden_host"} = JSON.decode!(res.resp_body)
      end

      # Non-loopback peer remote_ip
      remote =
        %{conn(:get, "/") | remote_ip: {192, 168, 1, 50}}
        |> with_host_header("127.0.0.1:4000")
        |> HostCheck.call(opts)

      assert remote.halted
      assert remote.status == 403
    end

    test "fails closed with 503 while runtime port table is initializing" do
      # Owned by the test process, so ExUnit frees it when the test exits.
      table = :ets.new(:init_ports, [:set, :public])

      opts = HostCheck.init(allowed_ports: {:runtime_table, table})
      res = conn(:get, "/") |> with_host_header("127.0.0.1:4000") |> HostCheck.call(opts)
      assert res.halted
      assert res.status == 503
      assert %{"error" => "server_initializing"} = JSON.decode!(res.resp_body)

      :ets.insert(table, {:ports, MapSet.new([4000])})
      ok = conn(:get, "/") |> with_host_header("127.0.0.1:4000") |> HostCheck.call(opts)
      refute ok.halted
      assert ok.assigns.ab_http_host.port == 4000
    end

    test "accepts IPv4, localhost and IPv6 loopback hosts and peers" do
      opts = HostCheck.init(allowed_ports: 4000)

      ipv4 = conn(:get, "/") |> with_host_header("127.0.0.1:4000") |> HostCheck.call(opts)
      refute ipv4.halted
      assert ipv4.assigns.ab_http_host.kind == :ipv4

      local = conn(:get, "/") |> with_host_header("LOCALHOST:4000") |> HostCheck.call(opts)
      refute local.halted
      assert local.assigns.ab_http_host.kind == :localhost

      ipv6 =
        %{conn(:get, "/") | remote_ip: {0, 0, 0, 0, 0, 0, 0, 1}}
        |> with_host_header("[::1]:4000")
        |> HostCheck.call(opts)

      refute ipv6.halted

      assert ipv6.assigns.ab_http_host == %{
               host: "[::1]",
               port: 4000,
               effective_port: 4000,
               kind: :ipv6
             }
    end
  end

  describe "RequireToken" do
    test "refuses missing, wrong, truncated, malformed, duplicate and oversized tokens" do
      token = Token.generate()
      opts = RequireToken.init(token: token)

      # Compiled Plug opts must never retain the plaintext token.
      refute String.contains?(inspect(opts, limit: :infinity), token)

      # Missing header
      c1 = RequireToken.call(conn(:get, "/"), opts)
      assert c1.halted
      assert c1.status == 401
      assert get_resp_header(c1, "www-authenticate") == [~s(Bearer realm="agent_builder")]
      assert %{"error" => "unauthorized"} = JSON.decode!(c1.resp_body)

      # Wrong, truncated, extended and malformed values all return uniform 401.
      truncated = binary_part(token, 0, 12)
      almost = binary_part(token, 0, byte_size(token) - 1)

      for auth <- [
            "Bearer wrong",
            "Bearer " <> truncated,
            "Bearer " <> almost,
            "Bearer " <> token <> "x",
            "Bearer ",
            "Bearer",
            "Basic " <> Base.encode64("user:pass"),
            "Bearer " <> String.duplicate("a", 600)
          ] do
        res = conn(:get, "/") |> put_req_header("authorization", auth) |> RequireToken.call(opts)
        assert res.halted
        assert res.status == 401
        assert %{"error" => "unauthorized"} = JSON.decode!(res.resp_body)
      end

      # Duplicate Authorization headers
      dup = %{
        conn(:get, "/")
        | req_headers: [
            {"authorization", "Bearer " <> token},
            {"authorization", "Bearer " <> token}
          ]
      }

      dup_res = RequireToken.call(dup, opts)
      assert dup_res.halted
      assert dup_res.status == 401
    end

    test "authenticates against SessionStore and respects expiry and revocation" do
      clock_pid = start_supervised!({Clock.Test, []}, id: make_ref())
      clock = Clock.Test.clock(clock_pid)

      store =
        start_supervised!(
          {SessionStore, clock: clock, default_ttl_ms: 1_000, sweep_interval_ms: nil},
          id: make_ref()
        )

      {:ok, handle} = SessionStore.handle(store)
      {:ok, token, session} = SessionStore.issue(store)
      opts = RequireToken.init(session_store: handle)

      ok =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer " <> token)
        |> RequireToken.call(opts)

      refute ok.halted

      assert ok.assigns.ab_http_session == %Session{
               id: session.id,
               issued_at_ms: session.issued_at_ms,
               expires_at_ms: session.expires_at_ms,
               metadata: %{}
             }

      :ok = Clock.Test.advance(clock, 1_000)

      expired =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer " <> token)
        |> RequireToken.call(opts)

      assert expired.halted
      assert expired.status == 401
    end

    test "supports opt-in custom header, cookie source and exempt paths" do
      token = Token.generate()

      opts =
        RequireToken.init(
          token: token,
          sources: [:bearer, {:header, "X-AB-Token"}, {:cookie, "__ab_session"}],
          exempt_paths: ["/healthz"]
        )

      refute RequireToken.call(conn(:get, "/healthz"), opts).halted

      via_header =
        conn(:get, "/api")
        |> put_req_header("x-ab-token", token)
        |> RequireToken.call(opts)

      refute via_header.halted

      via_cookie =
        conn(:get, "/api")
        |> put_req_header("cookie", "__ab_session=#{token}")
        |> RequireToken.call(opts)

      refute via_cookie.halted

      # A malformed Bearer header or wrong scheme is not bypassed by a valid cookie.
      for bad_auth <- ["Bearer bad", "Bearer bad token", "Basic " <> Base.encode64("user:pass")] do
        bypass_attempt =
          conn(:get, "/api")
          |> put_req_header("authorization", bad_auth)
          |> put_req_header("cookie", "__ab_session=#{token}")
          |> RequireToken.call(opts)

        assert bypass_attempt.halted
        assert bypass_attempt.status == 401
      end
    end

    test "raises ArgumentError on invalid backend options" do
      assert_raise ArgumentError, fn -> RequireToken.init([]) end
      assert_raise ArgumentError, fn -> RequireToken.init(token: "") end
      assert_raise ArgumentError, fn -> RequireToken.init(tokens: []) end
      assert_raise ArgumentError, fn -> RequireToken.init(token: "a", tokens: ["b"]) end
      assert_raise ArgumentError, fn -> RequireToken.init(token_digests: ["short"]) end

      assert_raise ArgumentError, fn ->
        RequireToken.init(token: Token.generate(), max_token_bytes: 32)
      end

      assert_raise ArgumentError, fn ->
        RequireToken.init(tokens: ["ok-token", Token.generate()], max_token_bytes: 32)
      end
    end
  end

  describe "BodyLimit" do
    test "preserves wrapper across inform/3 and delegates sock and ssl data" do
      opts = BodyLimit.init(max_body_bytes: 16, read_timeout: 5_000)

      conn =
        conn(:post, "/early", "hello")
        |> BodyLimit.call(opts)

      assert %{address: {127, 0, 0, 1}} = Plug.Conn.get_sock_data(conn)
      assert is_nil(Plug.Conn.get_ssl_data(conn))

      conn = Plug.Conn.inform(conn, 103, [{"link", "</app.css>; rel=preload"}])
      assert {:ok, "hello", conn} = Plug.Conn.read_body(conn)
      conn = Plug.Conn.send_resp(conn, 200, "ok")
      assert conn.status == 200
    end
  end

  describe "SecurityHeaders" do
    test "sets defensive headers including no-store and preserves explicit downstream values" do
      opts = SecurityHeaders.init([])

      default_res =
        conn(:get, "/")
        |> SecurityHeaders.call(opts)
        |> send_resp(200, "ok")

      assert get_resp_header(default_res, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(default_res, "x-frame-options") == ["DENY"]
      assert get_resp_header(default_res, "referrer-policy") == ["no-referrer"]
      assert get_resp_header(default_res, "cache-control") == ["no-store"]

      custom_res =
        conn(:get, "/")
        |> SecurityHeaders.call(opts)
        |> put_resp_header("cache-control", "private, max-age=60")
        |> send_resp(200, "ok")

      assert get_resp_header(custom_res, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(custom_res, "x-frame-options") == ["DENY"]
      assert get_resp_header(custom_res, "referrer-policy") == ["no-referrer"]
      assert get_resp_header(custom_res, "cache-control") == ["private, max-age=60"]
    end
  end

  describe "Pipeline" do
    test "enforces strict guard order, emits telemetry and never leaks tokens" do
      token = Token.generate()

      ref =
        Collector.attach([
          [:ab, :http, :request, :start],
          [:ab, :http, :request, :stop],
          [:ab, :http, :request, :exception],
          [:ab, :http, :headers, :rejected],
          [:ab, :http, :host, :rejected],
          [:ab, :http, :auth, :accepted],
          [:ab, :http, :auth, :rejected]
        ])

      on_exit(fn -> Collector.detach(ref) end)

      pipeline =
        Pipeline.init(
          plug: {TestEchoPlug, notify: self()},
          header_limits: [max_header_bytes: 128],
          host_check: [allowed_ports: 4000],
          require_token: [token: token]
        )

      logs =
        capture_log(fn ->
          # 1. Foreign Host is blocked before downstream plug runs.
          bad_host =
            conn(:get, "/secret-path?foo=bar")
            |> with_host_header("evil.com:4000")
            |> put_req_header("authorization", "Bearer " <> token)
            |> Pipeline.call(pipeline)

          assert bad_host.status == 403
          assert get_resp_header(bad_host, "x-content-type-options") == ["nosniff"]
          refute_received :downstream_called

          # 2. Missing token is blocked before downstream plug runs.
          no_token =
            conn(:get, "/ok")
            |> with_host_header("127.0.0.1:4000")
            |> Pipeline.call(pipeline)

          assert no_token.status == 401
          refute_received :downstream_called

          # 3. Valid loopback Host and token reaches downstream plug.
          valid =
            conn(:get, "/ok")
            |> with_host_header("127.0.0.1:4000")
            |> put_req_header("authorization", "Bearer " <> token)
            |> Pipeline.call(pipeline)

          assert valid.status == 200
          assert_received :downstream_called

          # 4. Downstream exception emits exception span and restores heap limit.
          assert_raise RuntimeError, "downstream boom", fn ->
            conn(:get, "/crash")
            |> with_host_header("127.0.0.1:4000")
            |> put_req_header("authorization", "Bearer " <> token)
            |> Pipeline.call(pipeline)
          end
        end)

      events = Collector.flush(ref)
      events_dump = inspect(events, limit: :infinity)

      assert Enum.any?(events, fn
               {[:ab, :http, :request, :stop], %{duration: _}, %{rung: 14}} -> true
               _ -> false
             end)

      assert Enum.any?(events, fn
               {[:ab, :http, :request, :exception], _, %{rung: 14}} -> true
               _ -> false
             end)

      assert Enum.any?(events, fn
               {[:ab, :http, :host, :rejected], %{count: 1}, %{reason: :foreign_host}} -> true
               _ -> false
             end)

      assert Enum.any?(events, fn
               {[:ab, :http, :auth, :rejected], %{count: 1}, %{reason: :missing_token}} -> true
               _ -> false
             end)

      assert Enum.any?(events, fn
               {[:ab, :http, :auth, :accepted], %{count: 1}, %{rung: 14}} -> true
               _ -> false
             end)

      refute String.contains?(logs, token)
      refute String.contains?(events_dump, token)
      refute String.contains?(events_dump, "secret-path")
      refute String.contains?(events_dump, "evil.com")
    end

    test "sanitizes MatchError and FunctionClauseError telemetry without leaking conn" do
      defmodule MissingAssignPlug do
        @behaviour Plug
        def init(opts), do: opts

        def call(%Plug.Conn{request_path: "/match"} = conn, _opts) do
          %{assigns: %{user: _user}} = conn
          conn
        end

        def call(%Plug.Conn{request_path: "/clause", assigns: %{user: _}} = conn, _opts) do
          conn
        end
      end

      token = Token.generate()
      cookie_secret = "cookie-secret-" <> Token.generate()

      ref = Collector.attach([[:ab, :http, :request, :exception]])
      on_exit(fn -> Collector.detach(ref) end)

      pipeline =
        Pipeline.init(
          plug: MissingAssignPlug,
          host_check: [allowed_ports: 4000],
          require_token: [token: token, sources: [:bearer, {:cookie, "__ab_session"}]]
        )

      assert_raise MatchError, fn ->
        conn(:get, "/match")
        |> with_host_header("127.0.0.1:4000")
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("cookie", "__ab_session=" <> cookie_secret)
        |> Pipeline.call(pipeline)
      end

      assert_raise FunctionClauseError, fn ->
        conn(:get, "/clause")
        |> with_host_header("127.0.0.1:4000")
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("cookie", "__ab_session=" <> cookie_secret)
        |> Pipeline.call(pipeline)
      end

      events = Collector.flush(ref)
      assert length(events) == 2

      reasons = Enum.map(events, fn {_, _, meta} -> meta.reason end)
      assert MatchError in reasons
      assert FunctionClauseError in reasons

      dump = inspect(events, limit: :infinity)
      refute String.contains?(dump, token)
      refute String.contains?(dump, cookie_secret)
    end
  end

  defp with_host_header(conn, value) do
    %{conn | host: value, req_headers: [{"host", value} | conn.req_headers]}
  end
end
