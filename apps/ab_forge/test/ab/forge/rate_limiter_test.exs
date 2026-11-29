defmodule AB.Forge.RateLimiterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Forge.{RateLimiter, Supervisor}
  alias AB.Observe.Clock
  alias AB.Observe.Clock.Test, as: TestClock

  defp start_forge_with_clock(context) do
    monotonic_ms = Map.get(context, :monotonic_ms, -500_000_000)
    clock_pid = start_supervised!({TestClock, monotonic_ms: monotonic_ms})
    clock = TestClock.clock(clock_pid)
    client_name = Module.concat(__MODULE__, :"Client_#{System.unique_integer([:positive])}")
    token_key = :"rl_token_#{System.unique_integer([:positive])}"
    Application.put_env(:ab_forge, token_key, "test_read")
    on_exit(fn -> Application.delete_env(:ab_forge, token_key) end)

    start_supervised!(
      {Supervisor,
       name: client_name,
       base_url: "http://127.0.0.1:4000",
       clock: clock,
       read_token_source: {:app_env, :ab_forge, token_key}}
    )

    {:ok, config} = Supervisor.fetch_config(client_name)
    {:ok, Map.merge(context, %{clock: clock, config: config, client_name: client_name})}
  end

  setup :start_forge_with_clock

  test "ordinary 200 with positive remaining never waits even with negative monotonic clock", %{
    clock: clock,
    config: config
  } do
    assert Clock.monotonic_time(clock, :millisecond) < 0
    now_s = div(Clock.system_time(clock, :millisecond), 1_000)

    headers = %{
      "x-ratelimit-limit" => ["5000"],
      "x-ratelimit-remaining" => ["4999"],
      "x-ratelimit-reset" => [Integer.to_string(now_s + 3_600)]
    }

    assert :ok =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               200,
               headers,
               nil,
               clock: clock
             )

    assert :ok = RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)
  end

  test "honours Retry-After delta-seconds on 429 and clears after clock advances", %{
    clock: clock,
    config: config
  } do
    assert {:rate_limited, :primary, 5_000} =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               429,
               %{"retry-after" => ["5"]},
               nil,
               clock: clock
             )

    assert {:wait, 5_000, :primary} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)

    :ok = TestClock.advance(clock, 3_000)

    assert {:wait, 2_000, :primary} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)

    :ok = TestClock.advance(clock, 2_000)
    assert :ok = RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)
  end

  test "honours x-ratelimit-remaining 0 and x-ratelimit-reset proactively", %{
    clock: clock,
    config: config
  } do
    now_s = div(Clock.system_time(clock, :millisecond), 1_000)
    reset_s = now_s + 12

    headers = %{
      "x-ratelimit-limit" => ["5000"],
      "x-ratelimit-remaining" => ["0"],
      "x-ratelimit-reset" => [Integer.to_string(reset_s)]
    }

    assert :ok =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               200,
               headers,
               nil,
               clock: clock
             )

    assert {:wait, 12_000, :proactive} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)

    snap = RateLimiter.snapshot(config.rate_limit_table, config.host_key)
    assert snap.remaining == 0
    assert snap.limit == 5000
    assert snap.reset_at_unix_s == reset_s
  end

  test "403 secondary limit without Retry-After waits >= 60s and backs off", %{
    clock: clock,
    config: config
  } do
    now_s = div(Clock.system_time(clock, :millisecond), 1_000)

    headers = %{
      "x-ratelimit-remaining" => ["4999"],
      "x-ratelimit-reset" => [Integer.to_string(now_s + 5)]
    }

    assert {:rate_limited, :secondary, 60_000} =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               403,
               headers,
               "You have exceeded a secondary rate limit. Please wait a few minutes.",
               clock: clock,
               secondary_default_wait_ms: 0
             )

    assert {:wait, 60_000, :secondary} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)

    :ok = TestClock.advance(clock, 60_000)

    assert {:rate_limited, :secondary, 120_000} =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               403,
               headers,
               "You have exceeded a secondary rate limit. Please wait a few minutes.",
               clock: clock
             )

    assert {:wait, 120_000, :secondary} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)
  end

  test "active rate-limit window survives RateLimiter crash (W1, B3)", %{
    clock: clock,
    config: config
  } do
    assert {:rate_limited, :primary, 10_000} =
             RateLimiter.record_response(
               config.rate_limiter,
               config.host_key,
               429,
               %{"retry-after" => ["10"]},
               nil,
               clock: clock
             )

    pid = Process.whereis(config.rate_limiter)
    assert is_pid(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

    assert {:wait, 10_000, :primary} =
             RateLimiter.check_wait(config.rate_limit_table, config.host_key, clock)
  end

  property "parse_headers never crashes on arbitrary header strings" do
    check all(
            retry_after <- StreamData.string(:printable),
            remaining <- StreamData.string(:printable),
            reset <- StreamData.string(:printable),
            limit <- StreamData.string(:printable)
          ) do
      headers = %{
        "retry-after" => [retry_after],
        "x-ratelimit-remaining" => [remaining],
        "x-ratelimit-reset" => [reset],
        "x-ratelimit-limit" => [limit]
      }

      parsed = RateLimiter.parse_headers(headers)
      assert is_map(parsed)
    end
  end
end
