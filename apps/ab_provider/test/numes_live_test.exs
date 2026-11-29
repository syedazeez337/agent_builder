defmodule AB.Provider.NumesLiveTest do
  use ExUnit.Case, async: false

  alias AB.Provider.{OpenAICompatible, Request}
  alias AB.Provider.Test.LiveSmoke

  @moduletag :live

  if Enum.any?(["NUMES_API_KEY", "NUMES_MODEL"], &(System.get_env(&1) in [nil, ""])) do
    @moduletag skip: "NUMES_API_KEY and NUMES_MODEL are required"
  end

  test "Numes completes a seeded tool round-trip and reports usage in one request" do
    LiveSmoke.guard!()

    call = %{"id" => "call_smoke", "tool" => "lookup", "arguments" => %{}}

    request = %Request{
      model: System.fetch_env!("NUMES_MODEL"),
      messages: [
        {:user, "What code did lookup return? Reply with the code only."},
        {:assistant, [call]},
        {:tool_result, "call_smoke", "BLUE"}
      ],
      tools: [
        %{
          "name" => "lookup",
          "description" => "Find the code",
          "input_schema" => %{"type" => "object"}
        }
      ],
      max_tokens: 256
    }

    LiveSmoke.assert_turn!(fn ->
      OpenAICompatible.turn(request,
        base_url: "https://api.numes.ai/api/v1",
        api_key: System.fetch_env!("NUMES_API_KEY"),
        max_retries: 0,
        on_event: nil
      )
    end)
  end
end
