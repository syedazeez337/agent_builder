defmodule AB.HTTPC.RetryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTPC.{Error, Request, Response, Retry}
  alias AB.Observe.Clock

  describe "idempotency and billable POST safety" do
    test "allows automatic retries for idempotent methods by default" do
      policy = Retry.new(max_retries: 2, jitter: & &1)

      for method <- [:get, :head, :options, :put, :delete] do
        req = Request.new!(method: method, url: "https://example.test/item")
        assert Retry.allowed_for_request?(policy, req)

        err = Error.from_transport(:econnreset, req.host_key, 1)

        assert {:retry, 200, :econnreset} =
                 Retry.decide(policy, req, {:error, err}, 1, Clock.system())
      end
    end

    test "never automatically retries POST or PATCH even when max_retries is set" do
      policy = Retry.new(max_retries: 3, jitter: & &1)

      for method <- [:post, :patch] do
        req =
          Request.new!(
            method: method,
            url: "https://api.example.test/v1/messages",
            max_retries: 5
          )

        refute Retry.allowed_for_request?(policy, req)

        err = Error.from_transport(:closed, req.host_key, 1)
        resp_503 = %Response{status: 503, headers: %{"retry-after" => ["1"]}}

        assert :halt == Retry.decide(policy, req, {:error, err}, 1, Clock.system())
        assert :halt == Retry.decide(policy, req, {:ok, resp_503}, 1, Clock.system())
      end
    end

    test "allows POST retries only with explicit opt-in" do
      policy = Retry.new(max_retries: 2, jitter: & &1)
      err = Error.from_transport(:econnreset, "api.example.test:443", 1)

      for opt <- [[allow_non_idempotent_retry: true], [idempotent: true], [retry: :always]] do
        req = Request.new!([method: :post, url: "https://api.example.test/v1/messages"] ++ opt)
        assert Retry.allowed_for_request?(policy, req)

        assert {:retry, 200, :econnreset} =
                 Retry.decide(policy, req, {:error, err}, 1, Clock.system())
      end
    end

    test "recomputes default idempotent=false when method option overrides GET struct or list to POST" do
      policy = Retry.new(max_retries: 3, jitter: & &1)

      get_req = Request.new!(method: :get, url: "https://api.example.test/v1/messages")
      assert get_req.idempotent

      {:ok, struct_post} = Request.build(get_req, method: :post)
      assert struct_post.method == :post
      refute struct_post.idempotent
      refute Retry.allowed_for_request?(policy, struct_post)

      {:ok, struct_explicit} = Request.build(get_req, method: :post, idempotent: true)
      assert struct_explicit.method == :post
      assert struct_explicit.idempotent
      assert Retry.allowed_for_request?(policy, struct_explicit)

      {:ok, kw_post} =
        Request.build([method: :get, url: "https://api.example.test/v1/messages"], method: :post)

      assert kw_post.method == :post
      refute kw_post.idempotent
      refute Retry.allowed_for_request?(policy, kw_post)
    end

    test "never retries TLS errors, circuit-open errors, or non-retryable 4xx statuses" do
      policy = Retry.new(max_retries: 3, jitter: & &1)
      req = Request.new!(method: :get, url: "https://example.test/item")

      tls_reason = {:tls_alert, {:unknown_ca, ~c"unknown ca"}}
      tls_err = Error.from_transport(tls_reason, req.host_key, 1)
      open_err = Error.new(:circuit_open, :circuit_open, host: req.host_key)

      assert :halt == Retry.decide(policy, req, {:error, tls_err}, 1, Clock.system())
      assert :halt == Retry.decide(policy, req, {:error, open_err}, 1, Clock.system())

      for status <- [200, 201, 400, 401, 403, 404, 422] do
        resp = %Response{status: status}
        assert :halt == Retry.decide(policy, req, {:ok, resp}, 1, Clock.system())
      end
    end
  end

  describe "Retry-After parsing (W4, W7)" do
    test "parses integer delta-seconds and IMF-fixdate HTTP-dates using injectable clock" do
      # 2026-10-21T07:27:55Z in Unix milliseconds.
      base_unix_ms = 1_792_567_675_000
      clock_server = start_supervised!({Clock.Test, system_ms: base_unix_ms})
      clock = Clock.Test.clock(clock_server)

      assert 0 == Retry.parse_retry_after("0", clock)
      assert 3_000 == Retry.parse_retry_after(" 3 ", clock)
      assert 5_000 == Retry.parse_retry_after("Wed, 21 Oct 2026 07:28:00 GMT", clock)
      # RFC 850 and ANSI C asctime() HTTP-dates.
      assert 5_000 == Retry.parse_retry_after("Wednesday, 21-Oct-26 07:28:00 GMT", clock)
      assert 5_000 == Retry.parse_retry_after("Wed Oct 21 07:28:00 2026", clock)

      # Past HTTP-date clamps to 0.
      assert 0 == Retry.parse_retry_after("Wed, 21 Oct 2026 07:27:00 GMT", clock)

      # Invalid or hostile values return nil.
      bad_values = [
        "",
        "-5",
        "not-a-date",
        "Wed, 99 Oct 2026 07:28:00 GMT",
        "Xxx, 21 Oct 2026 07:28:00 GMT"
      ]

      for bad <- bad_values do
        assert nil == Retry.parse_retry_after(bad, clock)
      end
    end

    test "halts retry when Retry-After exceeds max_retry_after_ms" do
      policy = Retry.new(max_retries: 3, max_retry_after_ms: 5_000, jitter: & &1)
      req = Request.new!(method: :get, url: "https://example.test/data")
      resp_ok = %Response{status: 429, headers: %{"retry-after" => ["4"]}}
      resp_long = %Response{status: 429, headers: %{"retry-after" => ["30"]}}

      assert {:retry, 4_000, {:http_status, 429}} =
               Retry.decide(policy, req, {:ok, resp_ok}, 1, Clock.system())

      assert :halt == Retry.decide(policy, req, {:ok, resp_long}, 1, Clock.system())
    end
  end

  describe "property tests (StreamData)" do
    property "backoff is always bounded between 0 and max_delay_ms" do
      check all(
              base <- StreamData.integer(1..1_000),
              extra <- StreamData.integer(0..10_000),
              attempt <- StreamData.integer(1..30)
            ) do
        max_delay = base + extra
        policy = Retry.new(base_delay_ms: base, max_delay_ms: max_delay)
        delay = Retry.backoff_ms(policy, attempt)
        assert delay >= 0 and delay <= max_delay
      end
    end

    property "non-idempotent POST without opt-in never retries regardless of max_retries" do
      check all(
              max_retries <- StreamData.integer(0..10),
              status <- StreamData.member_of([408, 429, 500, 502, 503, 504]),
              attempt <- StreamData.integer(1..5)
            ) do
        policy = Retry.new(max_retries: max_retries)

        req =
          Request.new!(
            method: :post,
            url: "https://example.test/billable",
            max_retries: max_retries
          )

        resp = %Response{status: status}
        assert :halt == Retry.decide(policy, req, {:ok, resp}, attempt, Clock.system())
      end
    end
  end
end
