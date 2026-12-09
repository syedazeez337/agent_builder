defmodule AB.Provider.OpenRouterSessionTest do
  use ExUnit.Case, async: true

  alias AB.HTTPC.TestServer
  alias AB.Provider.{Error, OpenAICompatible, Request, Result}

  defp sample_request do
    %Request{
      model: "deepseek/deepseek-v4.1-flash-1017",
      messages: [{:user, "hello"}],
      max_tokens: 32
    }
  end

  defp start_capture_server do
    fixture = File.read!(Path.join(__DIR__, "fixtures/numes_tool_result.sse"))
    receiver = self()

    start_supervised!(
      {TestServer,
       handler: fn request ->
         send(receiver, {:captured_headers, request.headers})
         {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, fixture}, :done]}
       end}
    )
  end

  test "sends x-session-id header when send_session_id is true and session_id is set" do
    server = start_capture_server()

    assert {:ok, %Result{}} =
             OpenAICompatible.turn(sample_request(),
               base_url: TestServer.info(server).url <> "/api/v1",
               api_key: "sk-or-v1-test",
               send_session_id: true,
               session_id: "01a23a47-6ffa-733f-9906-bba21d1d5703"
             )

    assert_received {:captured_headers, headers}
    assert headers["x-session-id"] == "01a23a47-6ffa-733f-9906-bba21d1d5703"
  end

  test "omits x-session-id header for non-openrouter endpoints when send_session_id is false" do
    server = start_capture_server()

    assert {:ok, %Result{}} =
             OpenAICompatible.turn(sample_request(),
               base_url: TestServer.info(server).url <> "/api/v1",
               api_key: "sk-numes-test",
               session_id: "01a23a47-6ffa-733f-9906-bba21d1d5703"
             )

    assert_received {:captured_headers, headers}
    refute Map.has_key?(headers, "x-session-id")
  end

  test "rejects invalid session_id containing control characters fail-closed" do
    assert {:error, %Error{type: :invalid_request, reason: :invalid_chat_options}} =
             OpenAICompatible.turn(sample_request(),
               base_url: "https://openrouter.ai/api/v1",
               api_key: "sk-or-v1-test",
               session_id: "bad\r\nheader"
             )
  end

  test "rejects empty session_id fail-closed" do
    assert {:error, %Error{type: :invalid_request, reason: :invalid_chat_options}} =
             OpenAICompatible.turn(sample_request(),
               base_url: "https://openrouter.ai/api/v1",
               api_key: "sk-or-v1-test",
               session_id: ""
             )
  end

  test "streams reasoning_content and round-trips it on subsequent assistant messages" do
    receiver = self()

    sse =
      [
        ~s(data: {"choices":[{"index":0,"delta":{"reasoning_content":"think step 1"}}]}\n\n),
        ~s(data: {"choices":[{"index":0,"delta":{"content":"final answer"},"finish_reason":"stop"}]}\n\n),
        "data: [DONE]\n\n"
      ]
      |> Enum.join()

    server =
      start_supervised!(
        {TestServer,
         handler: fn request ->
           send(receiver, {:captured_body, request.body})
           {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, sse}, :done]}
         end}
      )

    assert {:ok, %Result{content: [%{"reasoning" => "think step 1"}, "final answer"]}} =
             OpenAICompatible.turn(sample_request(),
               base_url: TestServer.info(server).url <> "/api/v1",
               api_key: "sk-or-v1-test"
             )

    assert_received {:captured_body, _}

    req2 = %Request{
      model: "deepseek/deepseek-v4.1-flash-1017",
      messages: [
        {:user, "hello"},
        {:assistant, [%{"reasoning" => "think step 1"}, "final answer"]},
        {:user, "next"}
      ],
      max_tokens: 32
    }

    assert {:ok, %Result{}} =
             OpenAICompatible.turn(req2,
               base_url: TestServer.info(server).url <> "/api/v1",
               api_key: "sk-or-v1-test"
             )

    assert_received {:captured_body, body2}
    decoded = JSON.decode!(body2)
    assistant_msg = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))
    assert assistant_msg["reasoning_content"] == "think step 1"
    assert assistant_msg["content"] == "final answer"
  end

  test "encodes multimodal user image_url parts for chat completions" do
    server = start_capture_server()
    receiver = self()

    fixture = File.read!(Path.join(__DIR__, "fixtures/numes_tool_result.sse"))

    body_server =
      start_supervised!(
        {TestServer,
         handler: fn request ->
           send(receiver, {:mm_body, request.body})
           {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, fixture}, :done]}
         end},
        id: :mm_server
      )

    _ = server

    req = %Request{
      model: "deepseek/deepseek-v4.1-flash-1017",
      messages: [
        {:user,
         ["Inspect this screenshot", %{"image_url" => "data:image/png;base64,iVBORw0KGgo="}]}
      ],
      max_tokens: 32
    }

    assert {:ok, %Result{}} =
             OpenAICompatible.turn(req,
               base_url: TestServer.info(body_server).url <> "/api/v1",
               api_key: "sk-or-v1-test"
             )

    assert_received {:mm_body, raw}
    decoded = JSON.decode!(raw)

    assert [
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "text", "text" => "Inspect this screenshot"},
                 %{
                   "type" => "image_url",
                   "image_url" => %{"url" => "data:image/png;base64,iVBORw0KGgo="}
                 }
               ]
             }
           ] = decoded["messages"]
  end
end
