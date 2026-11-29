defmodule AB.Provider.FailoverTest do
  use ExUnit.Case, async: false

  alias AB.HTTPC.TestServer
  alias AB.Observe.Chaos
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Telemetry.Collector
  alias AB.Provider.{Error, Failover, OpenAICompatible, Request, Result, Usage}
  alias AB.Provider.Failover.Cooldowns

  @primary_key "AB_PROVIDER_FAILOVER_PRIMARY_FIXTURE_KEY"
  @crow_key "AB_PROVIDER_FAILOVER_CROW_FIXTURE_KEY"

  setup do
    previous = for key <- [@primary_key, @crow_key], do: {key, System.get_env(key)}
    System.put_env(@primary_key, "sk-primary-fixture")
    System.put_env(@crow_key, "sk-crow-fixture")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)
  end

  for {status, headers} <- [
        {503, []},
        {429, [{"retry-after", "2"}]},
        {429, []},
        {404, []},
        {401, []},
        {403, []}
      ] do
    @status status
    @headers headers

    test "HTTP #{status} with #{length(headers)} Retry-After headers uses the next target" do
      {first, second, opts} = setup_targets(fn _ -> {:response, @status, @headers, ""} end)

      assert {:ok,
              %Result{
                target: :crow,
                stop_reason: :end_turn,
                content: ["Blue."],
                usage: %Usage{input_tokens: 12, output_tokens: 3, cost_nano_usd: 27}
              }} = Failover.turn(request(), opts)

      assert TestServer.request_count(first) == 1
      assert TestServer.request_count(second) == 1
    end
  end

  test "the configured model, key and base path belong to the selected target" do
    receiver = self()

    {first, second, opts} =
      setup_targets(fn request ->
        send(
          receiver,
          {:primary_request, request.headers["authorization"] == "Bearer sk-primary-fixture",
           JSON.decode!(request.body)["model"]}
        )

        {:response, 503, [], ""}
      end)

    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert_received {:primary_request, true, "primary/model:free"}
    assert_received {:requested, "/v1/chat/completions", true, "crow-model:free"}
    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 1
  end

  test "request timeout before response headers leaves the outcome unknown" do
    receiver = self()

    {first, second, opts} =
      setup_targets(
        fn _ ->
          send(receiver, :post_received)

          receive do
            :release -> :close_immediately
          after
            1_000 -> :close_immediately
          end
        end,
        timeout_ms: 100
      )

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert_received :post_received
    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "a disconnect after one byte of the stream leaves the outcome unknown" do
    {first, second, opts} =
      setup_targets(fn _ ->
        {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, "d"}, :drop]}
      end)

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "an explicitly unavailable in-band response can fail over before output" do
    {first, second, opts} = setup_targets(fn _ -> stream(fixture("crowllm_unavailable.sse")) end)
    receiver = self()

    assert {:ok, %Result{target: :crow}} =
             Failover.turn(request(), Keyword.put(opts, :on_event, &send(receiver, {:event, &1})))

    refute_received {:event, {:error, _}}
    assert_received {:event, {:message_stop, :end_turn}}
    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 1
  end

  test "an HTTP 502 marked provider_unavailable can use the next target" do
    {first, second, opts} =
      setup_targets(fn _ ->
        {:response, 502, [],
         ~s({"error":{"code":502,"metadata":{"error_type":"provider_unavailable"}}})}
      end)

    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 1
  end

  test "an unmarked HTTP 502 does not prove the request was rejected before processing" do
    {first, second, opts} = setup_targets(fn _ -> {:response, 502, [], ""} end)

    assert {:error, %Error{type: :server_error, status: 502, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "a marked in-band failure after text is unknown" do
    {first, second, opts} =
      setup_targets(fn _ ->
        stream(
          "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Partial\"}}]}\n\n" <>
            fixture("crowllm_unavailable.sse")
        )
      end)

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "a marked in-band failure after a usage frame is unknown" do
    {first, second, opts} =
      setup_targets(fn _ ->
        usage = ~s(data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":0}})
        stream(usage <> "\n\n" <> fixture("crowllm_unavailable.sse"))
      end)

    assert {:error, %Error{type: :timeout_unknown_outcome, outcome: :unknown, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "a marked error in the same frame as a tool delta is unknown" do
    {first, second, opts} =
      setup_targets(fn _ ->
        stream("""
        data: {"error":{"code":"provider_unavailable"},"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"lookup","arguments":"{}"}}]}}]}

        data: [DONE]

        """)
      end)

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "an unmarked in-band error before output is unknown" do
    {first, second, opts} =
      setup_targets(fn _ ->
        stream(fixture("numes_error.sse") |> String.split("\n\n", parts: 2) |> List.last())
      end)

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 0
  end

  test "both unavailable returns both target failures in order" do
    handler = fn _ -> {:response, 503, [], ""} end
    {first, second, opts} = setup_targets(handler, [], handler)

    assert {:error,
            %Error{
              type: :unavailable,
              reason: :targets_exhausted,
              attempts: [
                {:primary, %Error{status: 503}},
                {:crow, %Error{status: 503}}
              ]
            }} = Failover.turn(request(), opts)

    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 1
  end

  test "later turns honor Retry-After beyond the configured cooldown" do
    clock = start_supervised!(TestClock)

    {first, second, opts} =
      setup_targets(
        fn
          %{count: 1} -> {:response, 429, [{"retry-after", "2"}], ""}
          _ -> stream(fixture("crowllm_success.sse"))
        end,
        cooldown_ms: 50
      )

    opts = Keyword.put(opts, :clock, TestClock.clock(clock))
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert :ok = TestClock.jump(clock, 60_000)
    assert :ok = TestClock.advance(clock, 50)
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert TestServer.request_count(first) == 1
    assert TestServer.request_count(second) == 2
  end

  test "unavailable targets become eligible when the monotonic cooldown expires" do
    clock = start_supervised!(TestClock)

    {first, second, opts} =
      setup_targets(
        fn
          %{count: 1} -> {:response, 503, [], ""}
          _ -> stream(fixture("crowllm_success.sse"))
        end,
        cooldown_ms: 50
      )

    opts = Keyword.put(opts, :clock, TestClock.clock(clock))
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert :ok = TestClock.advance(clock, 50)
    assert {:ok, %Result{target: :primary}} = Failover.turn(request(), opts)
    assert TestServer.request_count(first) == 2
    assert TestServer.request_count(second) == 2
  end

  test "a huge Retry-After cannot extend the failover cooldown beyond ten minutes" do
    clock = start_supervised!(TestClock)

    {first, second, opts} =
      setup_targets(fn
        %{count: 1} -> {:response, 529, [{"retry-after", "86400"}], ""}
        _ -> stream(fixture("crowllm_success.sse"))
      end)

    opts = Keyword.put(opts, :clock, TestClock.clock(clock))
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert :ok = TestClock.advance(clock, 599_999)
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert TestServer.request_count(first) == 1

    assert :ok = TestClock.advance(clock, 1)
    assert {:ok, %Result{target: :primary}} = Failover.turn(request(), opts)
    assert TestServer.request_count(first) == 2
    assert TestServer.request_count(second) == 2
  end

  test "failover telemetry identifies targets without carrying credentials" do
    ref =
      Collector.attach(
        for action <- [:attempt, :failure, :skip, :success],
            do: [:ab, :provider, :failover, action]
      )

    on_exit(fn -> Collector.detach(ref) end)
    clock = start_supervised!(TestClock)
    {_, _, opts} = setup_targets(fn _ -> {:response, 503, [], ""} end)
    opts = Keyword.put(opts, :clock, TestClock.clock(clock))

    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
    assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)

    events = Collector.flush(ref)

    assert Enum.map(events, fn {[:ab, :provider, :failover, action], _, metadata} ->
             {action, metadata.target}
           end) == [
             {:attempt, :primary},
             {:failure, :primary},
             {:attempt, :crow},
             {:success, :crow},
             {:skip, :primary},
             {:attempt, :crow},
             {:success, :crow}
           ]

    encoded = :erlang.term_to_binary(events)

    leaked? =
      :binary.match(encoded, ["sk-primary-fixture", "sk-crow-fixture", @primary_key, @crow_key]) !=
        :nomatch

    refute leaked?
  end

  for reason <- [
        :econnrefused,
        :nxdomain,
        :handshake_failure,
        {:bad_cert, :hostname_check_failed}
      ] do
    @reason reason

    test "#{inspect(reason)} before send can use the next target" do
      {first, second, opts} =
        setup_targets(fn _ -> flunk("the refused request reached the gateway") end)

      host = TestServer.info(first).host_key

      fault =
        AB.Observe.Fault.error_at([:ab_httpc, :stream, :open], @reason,
          times: 1,
          scope: :global,
          when: &(&1.host == host)
        )

      on_exit(fn -> AB.Observe.Fault.clear(fault) end)

      assert {:ok, %Result{target: :crow}} = Failover.turn(request(), opts)
      assert_receive {:requested, _, true, _}, 1_000
      assert TestServer.request_count(second) == 1
      assert AB.Observe.Fault.hits(fault) == 1
      assert TestServer.request_count(first) == 0
    end
  end

  test "a TLS alert without proof of the connect phase leaves the outcome unknown" do
    {first, second, opts} = setup_targets(fn _ -> :close_immediately end)
    host = TestServer.info(first).host_key

    fault =
      AB.Observe.Fault.error_at(
        [:ab_httpc, :stream, :open],
        {:tls_alert, {:bad_certificate, ~c"peer alert"}},
        times: 1,
        scope: :global,
        when: &(&1.host == host)
      )

    on_exit(fn -> AB.Observe.Fault.clear(fault) end)

    assert {:error, %Error{type: :timeout_unknown_outcome, target: :primary}} =
             Failover.turn(request(), opts)

    assert TestServer.request_count(second) == 0
    assert AB.Observe.Fault.hits(fault) == 1
  end

  test "the cooldown cache restarts under load and bounds retained entries" do
    owner = Process.whereis(Cooldowns)

    assert {:ok, _} =
             Chaos.run(AB.Provider.Supervisor,
               kills: 1,
               concurrency: 2,
               load: fn -> Cooldowns.put({"test clock", "test route"}, 0, 10) end
             )

    refute Process.whereis(Cooldowns) == owner

    for id <- 1..1025 do
      assert :ok = Cooldowns.put({"test clock", <<id::32>>}, 20, 10)
    end

    assert :ets.info(Cooldowns, :size) <= 1024
  end

  defp setup_targets(first_handler, primary_opts \\ [], second_handler \\ nil) do
    receiver = self()

    second_handler =
      second_handler ||
        fn request ->
          send(
            receiver,
            {:requested, request.path,
             request.headers["authorization"] == "Bearer sk-crow-fixture",
             JSON.decode!(request.body)["model"]}
          )

          stream(fixture("crowllm_success.sse"))
        end

    first = start_supervised!({TestServer, handler: first_handler})
    second = start_supervised!({TestServer, handler: second_handler})
    {adapter, crow} = OpenAICompatible.crowllm_target("crow-model:free")
    rates = %{input_tokens: 1, output_tokens: 5, cache_read_tokens: 0, cache_write_tokens: 0}

    targets = [
      {OpenAICompatible,
       Keyword.merge(
         [
           name: :primary,
           model: "primary/model:free",
           api_key_env: @primary_key,
           base_url: TestServer.info(first).url <> "/api/v1"
         ],
         primary_opts
       )},
      {adapter,
       Keyword.merge(crow,
         name: :crow,
         api_key_env: @crow_key,
         base_url: TestServer.info(second).url <> "/v1",
         price_table: %{"crow-model:free" => rates}
       )}
    ]

    {first, second, [targets: targets]}
  end

  defp request,
    do: %Request{model: "placeholder", messages: [{:user, "Name one color."}], max_tokens: 16}

  defp fixture(name), do: File.read!(Path.join([__DIR__, "fixtures", name]))

  defp stream(body),
    do: {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, body}, :done]}
end
