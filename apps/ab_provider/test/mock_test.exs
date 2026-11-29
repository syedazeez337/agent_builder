defmodule AB.Provider.MockTest do
  use ExUnit.Case, async: true

  alias AB.Provider.{Error, Mock, Request, Result, Usage}

  test "replays a complete tool round-trip without shared mutable state" do
    {:ok, script} = Mock.load(Path.join(__DIR__, "fixtures/tool_round_trip.json"))

    request = %Request{
      model: "fixture-model",
      messages: [{:user, "Look up Berlin"}],
      max_tokens: 32
    }

    receiver = self()
    opts = [script: script, on_event: &send(receiver, {:event, &1})]

    assert {:ok, %Result{content: [call], stop_reason: :tool_use, usage: %Usage{input_tokens: 8}}} =
             Mock.turn(request, opts)

    assert call == %{"id" => "lookup_1", "tool" => "lookup", "arguments" => %{"city" => "Berlin"}}
    assert_received {:event, {:tool_use_start, 0, "lookup_1", "lookup"}}
    assert_received {:event, {:tool_use_stop, 0, ^call}}

    assert {:error, %Error{type: :invalid_request}} =
             Mock.turn(%{request | messages: [{:user, "Look up Paris"}]}, opts)

    messages = request.messages ++ [{:assistant, [call]}, {:tool_result, "lookup_1", "18 C"}]

    assert {:ok, %Result{content: ["Berlin is 18 C."], stop_reason: :end_turn}} =
             Mock.turn(%{request | messages: messages}, opts)

    assert {:ok, %Result{content: [^call]}} = Mock.turn(request, opts)
  end

  test "reports missing fixture and rejects an empty script" do
    assert {:error, %Error{type: :invalid_request}} = Mock.load(Path.join(__DIR__, "absent.json"))
    assert {:error, %Error{type: :invalid_request}} = Mock.decode(~s({"turns":[]}))
  end

  test "empty scripted input deltas do not replace a tool's initial empty object" do
    assert {:ok, script} =
             Mock.decode("""
             {
               "version": 1,
               "turns": [{
                 "messages": [["user", "Look up Berlin"]],
                 "events": [
                   ["tool_use_start", 0, "call", "lookup"],
                   ["tool_input_delta", 0, ""],
                   ["tool_use_stop", 0],
                   ["message_stop", "tool_use"]
                 ]
               }]
             }
             """)

    request = %Request{
      model: "fixture-model",
      messages: [{:user, "Look up Berlin"}],
      max_tokens: 32
    }

    assert {:ok, %Result{content: [%{"id" => "call", "arguments" => %{}}]}} =
             Mock.turn(request, script: script)
  end
end
