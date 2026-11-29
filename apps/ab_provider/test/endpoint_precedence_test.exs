defmodule AB.Provider.EndpointPrecedenceTest do
  use ExUnit.Case, async: false

  alias AB.HTTPC.TestServer
  alias AB.Provider.{OpenAICompatible, Request, Result}

  test "a turn's base URL keeps its credentials off the configured endpoint" do
    fixture = File.read!(Path.join(__DIR__, "fixtures/numes_tool_result.sse"))
    receiver = self()

    inherited =
      start_supervised!(
        {TestServer,
         handler: fn _ ->
           {:response, 403, [], ""}
         end}
      )

    selected =
      start_supervised!(
        {TestServer,
         handler: fn request ->
           send(
             receiver,
             {:selected_request, request.path,
              request.headers["authorization"] == "Bearer sk-fixture"}
           )

           {:stream, 200, [{"content-type", "text/event-stream"}], [{:chunk, fixture}, :done]}
         end}
      )

    previous = Application.fetch_env(:ab_provider, OpenAICompatible)

    on_exit(fn ->
      case previous do
        {:ok, options} -> Application.put_env(:ab_provider, OpenAICompatible, options)
        :error -> Application.delete_env(:ab_provider, OpenAICompatible)
      end
    end)

    inherited_endpoint = "http://localhost:#{TestServer.info(inherited).port}/chat/completions"
    Application.put_env(:ab_provider, OpenAICompatible, endpoint: inherited_endpoint)

    request = %Request{model: "test/numes-model", messages: [{:user, "Hello"}], max_tokens: 16}

    result =
      OpenAICompatible.turn(request,
        base_url: TestServer.info(selected).url <> "/api/v1",
        api_key: "sk-fixture"
      )

    assert TestServer.request_count(inherited) == 0
    assert TestServer.request_count(selected) == 1
    assert_received {:selected_request, "/api/v1/chat/completions", true}
    assert {:ok, %Result{}} = result
  end
end
