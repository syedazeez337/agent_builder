defmodule AB.Provider.AdapterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTPC.TestServer
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Fault
  alias AB.Observe.Telemetry.Collector
  alias AB.Provider.{Anthropic, Error, OpenAICompatible, Request, Result, Usage}

  @prices %{
    "fixture-model" => %{
      input_tokens: 10,
      output_tokens: 20,
      cache_read_tokens: 2,
      cache_write_tokens: 15
    }
  }

  for {adapter, fixture, index, tool_count} <- [
        {Anthropic, "anthropic_tool.sse", 1, 1},
        {OpenAICompatible, "openai_tool.sse", 0, 2}
      ] do
    @adapter adapter
    @fixture fixture
    @index index
    @tool_count tool_count

    test "#{inspect(adapter)} decodes split SSE and accounts for tool and cache tokens" do
      body = fixture(@fixture)
      receiver = self()
      splits = split(body, [3, 15, 31, 70, 198, div(byte_size(body), 2)])

      {server, opts} =
        serve(fn request ->
          send(receiver, {:request, request.method, request.body})
          sse(splits)
        end)

      assert {:ok, %Result{stop_reason: :tool_use, content: ["Checking. " | calls], usage: usage}} =
               @adapter.turn(
                 request(),
                 opts ++ [price_table: @prices, on_event: &send(receiver, &1)]
               )

      assert length(calls) == @tool_count
      [call | _] = calls
      assert call == %{"id" => "call_1", "tool" => "lookup", "arguments" => %{"city" => "Berlin"}}

      assert %Usage{
               input_tokens: 10,
               output_tokens: 5,
               cache_read_tokens: 3,
               cache_write_tokens: 4,
               cost_nano_usd: 266
             } = usage

      assert_received {:request, "POST", encoded}
      assert %{"model" => "fixture-model", "stream" => true} = JSON.decode!(encoded)
      assert_received {:text_delta, "Checking. "}
      index = @index
      assert_received {:tool_use_start, ^index, "call_1", "lookup"}
      assert_received {:tool_input_delta, ^index, ~s({"city":)}
      assert_received {:tool_input_delta, ^index, ~s("Berlin"})}
      assert_received {:tool_use_stop, ^index, ^call}
      assert_received {:usage, ^usage}
      assert_received {:message_stop, :tool_use}
      assert TestServer.request_count(server) == 1
    end

    test "#{inspect(adapter)} returns HTTP 429 with its retry-after and a bounded retry budget" do
      {server, opts} =
        serve(fn _ ->
          {:response, 429, [{"retry-after", "2"}], fixture("rate_limit.json")}
        end)

      assert {:error, %Error{type: :rate_limited, status: 429, retry_after_ms: 2_000}} =
               @adapter.turn(request(), Keyword.put(opts, :timeout_ms, 1_000))

      assert TestServer.request_count(server) == 1
    end

    test "#{inspect(adapter)} retries rejected 429 and 529 responses before a successful stream" do
      {server, opts} =
        serve(fn
          %{count: 1} -> {:response, 429, [{"retry-after", "0"}], fixture("rate_limit.json")}
          %{count: 2} -> {:response, 529, [{"retry-after", "0"}], fixture("overloaded.json")}
          _ -> sse([fixture(@fixture)])
        end)

      assert {:ok, %Result{}} = @adapter.turn(request(), Keyword.put(opts, :max_retries, 2))
      assert TestServer.request_count(server) == 3
    end

    test "#{inspect(adapter)} does not retry a dropped response after sending the POST" do
      {server, opts} =
        serve(fn _ ->
          {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, ": ping\n\n"}, :drop]}
        end)

      assert {:error, %Error{type: :timeout_unknown_outcome}} = @adapter.turn(request(), opts)
      assert TestServer.request_count(server) == 1
    end

    test "#{inspect(adapter)} does not retry a timeout after sending the POST" do
      receiver = self()

      {server, opts} =
        serve(fn _ ->
          {:stream, 200, [{"content-type", "text/event-stream"}], [{:await, receiver, :timeout}]}
        end)

      assert {:error, %Error{type: :timeout_unknown_outcome}} =
               @adapter.turn(request(), Keyword.put(opts, :chunk_timeout_ms, 100))

      assert TestServer.request_count(server) == 1
    end
  end

  for {adapter, fixture, error_type} <- [
        {Anthropic, "anthropic_error.sse", :overloaded},
        {OpenAICompatible, "openai_error.sse", :invalid_request}
      ] do
    @adapter adapter
    @failure_fixture fixture
    @error_type error_type

    test "#{inspect(adapter)} delivers an error event after HTTP 200 without retrying" do
      {server, opts} = serve(fn _ -> sse([fixture(@failure_fixture)]) end)
      receiver = self()
      error_type = @error_type

      assert {:error,
              %Error{type: ^error_type, reason: :provider_stream_error, status: 200} = error} =
               @adapter.turn(request(), opts ++ [on_event: &send(receiver, &1)])

      assert_received {:error, ^error}
      refute_received {:message_stop, _}
      assert TestServer.request_count(server) == 1
    end
  end

  test "encodes Anthropic history, tool schemas, and configured effort" do
    caller = self()

    {_server, opts} =
      serve(fn %{body: body} ->
        send(caller, {:json, JSON.decode!(body)})
        sse([fixture("anthropic_tool.sse")])
      end)

    assert {:ok, _} =
             Anthropic.turn(tool_history(), opts ++ [reasoning_models: ["fixture-model"]])

    assert_received {:json,
                     %{
                       "system" => "Use tools.",
                       "output_config" => %{"effort" => "high"},
                       "tools" => [%{"input_schema" => %{"type" => "object"}}],
                       "messages" => [
                         %{"role" => "user"},
                         %{
                           "role" => "assistant",
                           "content" => [
                             %{"type" => "text", "text" => "Checking"},
                             %{"type" => "tool_use", "id" => "prior", "input" => %{}}
                           ]
                         },
                         %{
                           "role" => "user",
                           "content" => [%{"type" => "tool_result", "tool_use_id" => "prior"}]
                         }
                       ]
                     }}
  end

  test "encodes OpenAI-compatible tool history, function schemas, and configured effort" do
    caller = self()

    {_server, opts} =
      serve(fn %{body: body} ->
        send(caller, {:json, JSON.decode!(body)})
        sse([fixture("openai_tool.sse")])
      end)

    assert {:ok, _} =
             OpenAICompatible.turn(tool_history(), opts ++ [reasoning_models: ["fixture-model"]])

    assert_received {:json,
                     %{
                       "reasoning_effort" => "high",
                       "stream_options" => %{"include_usage" => true},
                       "tools" => [
                         %{
                           "type" => "function",
                           "function" => %{"parameters" => %{"type" => "object"}}
                         }
                       ],
                       "messages" => [
                         %{"role" => "system"},
                         %{"role" => "user"},
                         %{
                           "role" => "assistant",
                           "content" => "Checking",
                           "tool_calls" => [
                             %{
                               "id" => "prior",
                               "function" => %{"name" => "lookup", "arguments" => "{}"}
                             }
                           ]
                         },
                         %{"role" => "tool", "tool_call_id" => "prior", "content" => "found"}
                       ]
                     }}
  end

  test "rejects malformed SSE JSON and a clean EOF without a provider terminal marker" do
    for adapter <- [Anthropic, OpenAICompatible] do
      {_server, malformed} = serve(fn _ -> sse(["data: {\n\n"]) end)

      assert {:error, %Error{type: :server_error, reason: :malformed_stream}} =
               adapter.turn(request(), malformed)

      {_server, truncated} = serve(fn _ -> sse([": ping\n\n"]) end)

      assert {:error, %Error{type: :timeout_unknown_outcome, reason: :missing_message_stop}} =
               adapter.turn(request(), truncated)
    end
  end

  test "Anthropic completes a zero-argument tool without emitting an empty JSON delta" do
    {_server, opts} = serve(fn _ -> sse([fixture("anthropic_empty_tool_input.sse")]) end)
    receiver = self()

    assert {:ok, %Result{content: [call], stop_reason: :tool_use}} =
             Anthropic.turn(request(), opts ++ [on_event: &send(receiver, &1)])

    assert call == %{"id" => "call_no_args", "tool" => "lookup", "arguments" => %{}}
    assert_received {:tool_use_stop, 0, ^call}
    refute_received {:tool_input_delta, 0, ""}
  end

  test "OpenAI-compatible streams normalize null cache counts in both usage formats" do
    {_server, opts} = serve(fn _ -> sse([fixture("openai_null_cache_usage.sse")]) end)
    receiver = self()

    assert {:ok, %Result{usage: usage}} =
             OpenAICompatible.turn(
               request(),
               opts ++ [price_table: @prices, on_event: &send(receiver, &1)]
             )

    assert usage == %Usage{input_tokens: 17, output_tokens: 5, cost_nano_usd: 270}
    assert_received {:usage, ^usage}
    assert_received {:usage, ^usage}
  end

  test "OpenAI-compatible empty text and refusal deltas leave content and stop reason intact" do
    {_server, opts} = serve(fn _ -> sse([fixture("openai_empty_deltas.sse")]) end)
    receiver = self()

    assert {:ok, %Result{content: ["Done."], stop_reason: :end_turn}} =
             OpenAICompatible.turn(request(), opts ++ [on_event: &send(receiver, &1)])

    assert_received {:text_delta, "Done."}
    refute_received {:text_delta, ""}
  end

  test "Anthropic encodes consecutive tool results in one ordered user message" do
    receiver = self()

    {_server, opts} =
      serve(fn %{body: body} ->
        send(receiver, {:messages, JSON.decode!(body)["messages"]})
        sse([fixture("anthropic_empty_tool_input.sse")])
      end)

    first = %{"id" => "berlin", "tool" => "lookup", "arguments" => %{"city" => "Berlin"}}
    second = %{"id" => "oslo", "tool" => "lookup", "arguments" => %{"city" => "Oslo"}}

    messages = [
      {:user, "Look up both cities."},
      {:assistant, [first, second]},
      {:tool_result, "berlin", "18 C"},
      {:tool_result, "oslo", "12 C"}
    ]

    result = Anthropic.turn(%{request() | messages: messages}, opts)

    assert_received {:messages,
                     [
                       %{"role" => "user"},
                       %{
                         "role" => "assistant",
                         "content" => [%{"id" => "berlin"}, %{"id" => "oslo"}]
                       },
                       %{
                         "role" => "user",
                         "content" => [
                           %{
                             "type" => "tool_result",
                             "tool_use_id" => "berlin",
                             "content" => "18 C"
                           },
                           %{
                             "type" => "tool_result",
                             "tool_use_id" => "oslo",
                             "content" => "12 C"
                           }
                         ]
                       }
                     ]}

    assert {:ok, %Result{}} = result
  end

  test "both adapters reject an invalid reasoning model list before opening a stream" do
    {server, opts} = serve(fn _ -> sse([fixture("openai_empty_deltas.sse")]) end)

    for adapter <- [Anthropic, OpenAICompatible],
        effort <- [nil, :high],
        models <- [nil, "fixture-model", ["another-model" | :invalid_tail]] do
      assert {:error, %Error{type: :invalid_request, reason: :unsupported_reasoning_effort}} =
               adapter.turn(
                 %{request() | reasoning_effort: effort},
                 opts ++ [reasoning_models: models]
               )
    end

    assert TestServer.request_count(server) == 0
  end

  test "Numes base URL, bearer authorization and tool round-trip with reported usage costs" do
    receiver = self()

    {server, opts} =
      serve(fn request ->
        send(
          receiver,
          {:numes_request, request.path, request.headers["authorization"] == "Bearer sk-fixture",
           JSON.decode!(request.body)}
        )

        name = if request.count == 1, do: "numes_tool.sse", else: "numes_tool_result.sse"
        sse([fixture(name)])
      end)

    model = "test/numes-model:free"
    request = %{request() | model: model}
    rates = Map.fetch!(@prices, "fixture-model")

    opts = [
      base_url: opts[:endpoint] <> "/api/v1/",
      api_key: "sk-fixture",
      price_table: %{model => rates}
    ]

    assert {:ok, %Result{content: [call], stop_reason: :tool_use, usage: usage}} =
             OpenAICompatible.turn(request, opts)

    assert call == %{
             "id" => "call_numes_1",
             "tool" => "lookup",
             "arguments" => %{"city" => "Berlin"}
           }

    assert %{provider_reported_cost: 0.000017, cost_nano_usd: 340} = usage

    history = request.messages ++ [{:assistant, [call]}, {:tool_result, "call_numes_1", "18 C"}]

    assert {:ok, %Result{content: ["Berlin is 18 C."], stop_reason: :end_turn, usage: usage}} =
             OpenAICompatible.turn(
               %{request | messages: history},
               opts
               |> Keyword.delete(:price_table)
               |> Keyword.update!(:base_url, &String.trim_trailing(&1, "/"))
             )

    assert %{provider_reported_cost: 0.000021, cost_nano_usd: nil} = usage

    assert_received {:numes_request, "/api/v1/chat/completions", true,
                     %{"model" => ^model, "stream" => true}}

    assert_received {:numes_request, "/api/v1/chat/completions", true,
                     %{
                       "messages" => [
                         %{"role" => "user"},
                         %{"role" => "assistant", "tool_calls" => [%{"id" => "call_numes_1"}]},
                         %{
                           "role" => "tool",
                           "tool_call_id" => "call_numes_1",
                           "content" => "18 C"
                         }
                       ]
                     }}

    assert TestServer.request_count(server) == 2
  end

  test "Numes terminal error chunks retain their classification and are never retried" do
    {server, opts} = serve(fn _ -> sse([fixture("numes_error.sse")]) end)
    receiver = self()

    assert {:error,
            %Error{type: :overloaded, status: 200, reason: :provider_stream_error} = error} =
             OpenAICompatible.turn(request(), opts ++ [on_event: &send(receiver, &1)])

    assert_received {:text_delta, "Partial "}
    assert_received {:error, ^error}
    refute_received {:message_stop, _}
    assert TestServer.request_count(server) == 1
  end

  test "Numes emits reported final usage without substituting for price-table cost" do
    {_server, opts} = serve(fn _ -> sse([fixture("numes_tool_result.sse")]) end)
    receiver = self()

    ref =
      Collector.attach([[:ab, :provider, :turn, :usage]],
        filter: fn {_, _, metadata} -> metadata[:agent] == "numes-reported-cost-test" end
      )

    on_exit(fn -> Collector.detach(ref) end)

    assert {:ok, %Result{usage: usage}} =
             AB.Observe.Log.with_context(%{agent: "numes-reported-cost-test"}, fn ->
               OpenAICompatible.turn(request(), opts ++ [on_event: &send(receiver, &1)])
             end)

    assert %{provider_reported_cost: 0.000021, cost_nano_usd: nil} = usage
    assert_received {:usage, ^usage}
    assert [{[:ab, :provider, :turn, :usage], measurements, _}] = Collector.flush(ref)

    assert measurements == %{
             input_tokens: 30,
             output_tokens: 4,
             cache_read_tokens: 0,
             cache_write_tokens: 0
           }
  end

  test "retries a confirmed connection refusal on the monotonic clock" do
    {server, opts} = serve(fn _ -> sse([fixture("anthropic_tool.sse")]) end)
    ref = http_fault(server, :open, {:error, :econnrefused})
    clock = start_supervised!(TestClock)
    tasks = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        Anthropic.turn(request(), opts ++ [clock: TestClock.clock(clock), timeout_ms: 1_000])
      end)

    assert :ok = TestClock.await_pending(clock, 1)
    assert TestServer.request_count(server) == 0
    assert :ok = TestClock.jump(clock, 3_600_000)
    assert TestClock.pending(clock) == 1
    assert TestServer.request_count(server) == 0
    assert :ok = TestClock.advance(clock, 100)
    assert {:ok, %Result{}} = Task.await(task, 2_000)
    assert Fault.hits(ref) == 1
    assert TestServer.request_count(server) == 1
  end

  test "isolates a crashed stream and leaves later turns usable" do
    {server, opts} = serve(fn _ -> sse([fixture("openai_tool.sse")]) end)
    ref = http_fault(server, :chunk, :kill)

    assert {:error, %Error{type: :timeout_unknown_outcome}} =
             OpenAICompatible.turn(request(), opts)

    assert Fault.hits(ref) == 1
    assert TestServer.request_count(server) == 1
    assert {:ok, %Result{}} = OpenAICompatible.turn(request(), opts)
    assert TestServer.request_count(server) == 2
  end

  test "bounds an incomplete SSE event" do
    {server, opts} =
      serve(fn _ -> sse(["data: " <> String.duplicate("a", 1024 * 1024) <> "\n\n"]) end)

    assert {:error, %Error{type: :server_error, reason: :malformed_stream}} =
             OpenAICompatible.turn(request(), opts)

    assert TestServer.request_count(server) == 1
  end

  test "retries rejected 529 without Retry-After up to max_retries and respects max_retries: 0" do
    clock = start_supervised!(TestClock)
    tasks = start_supervised!(Task.Supervisor)

    {server, opts} =
      serve(fn
        %{count: 1} -> {:response, 529, [], fixture("overloaded.json")}
        _ -> sse([fixture("anthropic_tool.sse")])
      end)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        Anthropic.turn(request(), opts ++ [clock: TestClock.clock(clock), max_retries: 1])
      end)

    assert :ok = TestClock.await_pending(clock, 1)
    assert TestServer.request_count(server) == 1
    assert :ok = TestClock.advance(clock, 250)
    assert {:ok, %Result{}} = Task.await(task, 2_000)
    assert TestServer.request_count(server) == 2

    {no_retry_server, no_retry_opts} =
      serve(fn _ -> {:response, 529, [], fixture("overloaded.json")} end)

    assert {:error, %Error{type: :overloaded, status: 529, retry_after_ms: nil}} =
             Anthropic.turn(request(), Keyword.put(no_retry_opts, :max_retries, 0))

    assert TestServer.request_count(no_retry_server) == 1
  end

  test "treats a connection closed before response headers as an unknown outcome when retries are exhausted" do
    clock = start_supervised!(TestClock)
    tasks = start_supervised!(Task.Supervisor)
    {server, opts} = serve(fn _ -> :close_immediately end)

    assert {:error, %Error{type: :timeout_unknown_outcome}} =
             Anthropic.turn(request(), Keyword.put(opts, :max_retries, 0))

    assert TestServer.request_count(server) == 1

    # With max_retries: 1, pre-response :closed retries once on the monotonic clock
    # and recovers if the next connection succeeds.
    {recover_server, recover_opts} =
      serve(fn
        %{count: 1} -> :close_immediately
        _ -> sse([fixture("anthropic_tool.sse")])
      end)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        Anthropic.turn(request(), recover_opts ++ [clock: TestClock.clock(clock), max_retries: 1])
      end)

    assert :ok = TestClock.await_pending(clock, 1)
    assert TestServer.request_count(recover_server) == 1
    assert :ok = TestClock.advance(clock, 250)
    assert {:ok, %Result{}} = Task.await(task, 2_000)
    assert TestServer.request_count(recover_server) == 2
  end

  test "retries HTTP 503 and marked 502 with exponential backoff, but never retries unmarked 500/502 or nxdomain" do
    clock = start_supervised!(TestClock)
    tasks = start_supervised!(Task.Supervisor)

    {server, opts} =
      serve(fn
        %{count: 1} ->
          {:response, 503, [], ""}

        %{count: 2} ->
          {:response, 502, [],
           ~s({"error":{"code":502,"metadata":{"error_type":"provider_unavailable"}}})}

        _ ->
          sse([fixture("openai_tool.sse")])
      end)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        OpenAICompatible.turn(request(), opts ++ [clock: TestClock.clock(clock), max_retries: 2])
      end)

    assert :ok = TestClock.await_pending(clock, 1)
    assert TestServer.request_count(server) == 1
    assert :ok = TestClock.advance(clock, 250)

    assert :ok = TestClock.await_pending(clock, 1)
    assert TestServer.request_count(server) == 2
    assert :ok = TestClock.advance(clock, 500)

    assert {:ok, %Result{}} = Task.await(task, 2_000)
    assert TestServer.request_count(server) == 3

    # Unmarked HTTP 500 and 502 are not proven :not_processed, so never retried.
    for status <- [500, 502] do
      {unmarked_server, unmarked_opts} = serve(fn _ -> {:response, status, [], ""} end)

      assert {:error, %Error{type: :server_error, status: ^status}} =
               OpenAICompatible.turn(request(), Keyword.put(unmarked_opts, :max_retries, 3))

      assert TestServer.request_count(unmarked_server) == 1
    end

    # :nxdomain is excluded from transport retries.
    {nx_server, nx_opts} = serve(fn _ -> sse([fixture("openai_tool.sse")]) end)
    ref = http_fault(nx_server, :open, {:error, :nxdomain})

    assert {:error, %Error{type: :transport, reason: :nxdomain, outcome: :not_processed}} =
             OpenAICompatible.turn(request(), Keyword.put(nx_opts, :max_retries, 3))

    assert Fault.hits(ref) == 1
    assert TestServer.request_count(nx_server) == 0
  end

  test "skips retry when backoff exceeds remaining deadline on monotonic clock" do
    clock = start_supervised!(TestClock)
    {server, opts} = serve(fn _ -> {:response, 503, [], ""} end)

    assert {:error, %Error{type: :server_error, status: 503, outcome: :not_processed}} =
             OpenAICompatible.turn(
               request(),
               opts ++ [clock: TestClock.clock(clock), timeout_ms: 200, max_retries: 3]
             )

    assert TestServer.request_count(server) == 1
  end

  test "reports a streamed OpenAI refusal with no usage when it is omitted" do
    {_server, opts} =
      serve(fn _ ->
        sse([
          chat_event(%{"refusal" => "I cannot help with that."}, nil),
          chat_event(%{}, "stop"),
          "data: [DONE]\n\n"
        ])
      end)

    assert {:ok,
            %Result{content: ["I cannot help with that."], stop_reason: :refusal, usage: nil}} =
             OpenAICompatible.turn(request(), opts)
  end

  test "never treats absent OpenAI tool arguments as an empty object" do
    {_server, opts} =
      serve(fn _ ->
        sse([
          chat_event(
            %{
              "tool_calls" => [
                %{"index" => 0, "id" => "call", "function" => %{"name" => "lookup"}}
              ]
            },
            nil
          ),
          chat_event(%{}, "tool_calls"),
          "data: [DONE]\n\n"
        ])
      end)

    assert {:error, %Error{type: :server_error, reason: :malformed_stream}} =
             OpenAICompatible.turn(request(), opts)
  end

  test "keeps authorization and remote content out of provider telemetry" do
    receiver = self()

    {server, opts} =
      serve(fn %{headers: headers} ->
        send(
          receiver,
          {:authorization_received, headers["authorization"] == "Bearer fixture-key"}
        )

        sse([fixture("openai_error.sse")])
      end)

    ref =
      Collector.attach(
        [
          [:ab, :provider, :turn, :run, :start],
          [:ab, :provider, :turn, :run, :stop],
          [:ab, :provider, :turn, :failure]
        ],
        filter: fn {_, _, metadata} ->
          metadata[:rung] == 7 and metadata[:agent] == "fixture-telemetry-test"
        end
      )

    on_exit(fn -> Collector.detach(ref) end)

    assert {:error, %Error{type: :invalid_request}} =
             AB.Observe.Log.with_context(%{agent: "fixture-telemetry-test"}, fn ->
               OpenAICompatible.turn(request(), opts)
             end)

    assert_received {:authorization_received, true}
    assert TestServer.request_count(server) == 1

    events = Collector.flush(ref)
    assert length(events) == 3
    refute inspect(events) =~ "fixture-key"
    refute inspect(events) =~ "a remote message"
    refute inspect(events) =~ "Look up Berlin"
  end

  test "rejects malformed local message lists before making a POST" do
    {server, opts} = serve(fn _ -> flunk("invalid request reached the server") end)

    for messages <- [[{:user, "hello"} | :tail], [{:assistant, ["hello" | :tail]}]] do
      assert {:error, %Error{type: :invalid_request}} =
               OpenAICompatible.turn(%{request() | messages: messages}, opts)
    end

    assert TestServer.request_count(server) == 0
  end

  property "streamed tool JSON is reconstructed across arbitrary UTF-8 string boundaries" do
    check all(
            city <- string(:printable, max_length: 80),
            split_at <- integer(0..100)
          ) do
      json = JSON.encode!(%{"city" => city})
      {left, right} = String.split_at(json, split_at)

      script = %{
        "version" => 1,
        "turns" => [
          %{
            "messages" => [["user", "Look up Berlin"]],
            "events" => [
              ["tool_use_start", 0, "call", "lookup"],
              ["tool_input_delta", 0, left],
              ["tool_input_delta", 0, right],
              ["tool_use_stop", 0],
              ["message_stop", "tool_use"]
            ]
          }
        ]
      }

      assert {:ok, decoded} = AB.Provider.Mock.decode(JSON.encode!(script))

      assert {:ok, %Result{content: [%{"arguments" => %{"city" => ^city}}]}} =
               AB.Provider.Mock.turn(request(), script: decoded)
    end
  end

  defp request do
    %Request{
      model: "fixture-model",
      messages: [{:user, "Look up Berlin"}],
      max_tokens: 32,
      tools: [
        %{
          "name" => "lookup",
          "description" => "Look up a city",
          "input_schema" => %{"type" => "object"}
        }
      ]
    }
  end

  defp tool_history do
    call = %{"id" => "prior", "tool" => "lookup", "arguments" => %{}}

    messages = [
      {:system, "Use tools."},
      {:user, "Look up Berlin"},
      {:assistant, ["Checking", call]},
      {:tool_result, "prior", "found"}
    ]

    %{request() | messages: messages, reasoning_effort: :high}
  end

  defp serve(handler) do
    server = start_supervised!({TestServer, handler: handler})
    {server, [endpoint: TestServer.info(server).url, api_key: "fixture-key"]}
  end

  test "OpenRouter target and trailing empty-delta usage SSE chunk" do
    {OpenAICompatible, target_opts} =
      OpenAICompatible.openrouter_target("deepseek/deepseek-v4.1-flash-1017")

    assert target_opts[:name] == :openrouter
    assert target_opts[:base_url] == "https://openrouter.ai/api/v1"
    assert target_opts[:api_key_env] == "OPENROUTER_API_KEY"
    assert target_opts[:include_usage] == true

    usage_chunk =
      "data: " <>
        JSON.encode!(%{
          "choices" => [
            %{
              "index" => 0,
              "delta" => %{"content" => "", "role" => "assistant"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{
            "prompt_tokens" => 35,
            "completion_tokens" => 14,
            "cost" => 0.0000273
          }
        }) <> "\n\n"

    {_server, opts} =
      serve(fn _ ->
        sse([
          chat_event(%{"content" => "BLUE", "role" => "assistant"}, nil),
          chat_event(%{"content" => "", "role" => "assistant"}, "stop"),
          usage_chunk,
          "data: [DONE]\n\n"
        ])
      end)

    assert {:ok, %Result{content: ["BLUE"], stop_reason: :end_turn, usage: usage}} =
             OpenAICompatible.turn(request(), opts)

    assert usage.input_tokens == 35
    assert usage.output_tokens == 14
    assert usage.provider_reported_cost == 0.0000273

    # Slow TTFB exceeding ab_httpc's 80ms client receive_timeout still succeeds
    # because AB.Provider.HTTP propagates open_timeout from timeout_ms.
    tight_client = :"ab_provider_tight_ttfb_#{System.unique_integer([:positive])}"
    start_supervised!({AB.HTTPC.Supervisor, name: tight_client, receive_timeout: 80})

    {_slow_server, slow_opts} =
      serve(fn _ ->
        receive do
        after
          160 -> :ok
        end

        sse([
          chat_event(%{"content" => "AFTER_THINKING", "role" => "assistant"}, "stop"),
          "data: [DONE]\n\n"
        ])
      end)

    assert {:ok, %Result{content: ["AFTER_THINKING"], stop_reason: :end_turn}} =
             OpenAICompatible.turn(
               request(),
               Keyword.merge(slow_opts, client: tight_client, timeout_ms: 5_000)
             )

    # Trailing non-empty content after finish_reason must still be rejected.
    bad_chunk =
      "data: " <>
        JSON.encode!(%{
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "EXTRA"}, "finish_reason" => "stop"}
          ]
        }) <> "\n\n"

    {_bad_server, bad_opts} =
      serve(fn _ ->
        sse([
          chat_event(%{"content" => "BLUE"}, "stop"),
          bad_chunk,
          "data: [DONE]\n\n"
        ])
      end)

    assert {:error, %Error{reason: :malformed_stream}} =
             OpenAICompatible.turn(request(), bad_opts)
  end

  defp http_fault(server, point, action) do
    host = TestServer.info(server).host_key

    ref =
      Fault.inject([:ab_httpc, :stream, point], action,
        scope: :global,
        times: 1,
        when: &(&1.host == host)
      )

    on_exit(fn -> Fault.clear(ref) end)
    ref
  end

  defp fixture(name), do: File.read!(Path.join([__DIR__, "fixtures", name]))

  defp chat_event(delta, reason) do
    payload = %{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => reason}]}
    "data: " <> JSON.encode!(payload) <> "\n\n"
  end

  defp sse(chunks) do
    {:stream, 200, [{"content-type", "text/event-stream"}],
     Enum.map(chunks, &{:chunk, &1}) ++ [:done]}
  end

  defp split(body, offsets) do
    offsets = [0 | offsets] ++ [byte_size(body)]

    for [left, right] <- Enum.chunk_every(offsets, 2, 1, :discard),
        do: binary_part(body, left, right - left)
  end
end
