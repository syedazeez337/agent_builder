defmodule AB.Provider.LiveTest.Config do
  @moduledoc false

  @spec ready?(String.t() | nil, String.t() | nil) :: boolean()
  def ready?(key, model), do: key not in [nil, ""] and model not in [nil, ""]
end

defmodule AB.Provider.LiveTest do
  use ExUnit.Case, async: true

  alias AB.Provider.{Anthropic, Request, Result}
  alias AB.Provider.LiveTest.Config

  test "live smoke requires both the API key and model" do
    for missing <- [nil, ""] do
      refute Config.ready?(missing, "fixture-model")
      refute Config.ready?("fixture-key", missing)
    end

    assert Config.ready?("fixture-key", "fixture-model")
  end

  @tag :live
  unless Config.ready?(System.get_env("ANTHROPIC_API_KEY"), System.get_env("ANTHROPIC_MODEL")) do
    @tag skip: "ANTHROPIC_API_KEY and ANTHROPIC_MODEL are required"
  end

  test "Anthropic answers a seeded tool round-trip in one small request" do
    call = %{"id" => "toolu_smoke", "tool" => "lookup", "arguments" => %{}}

    request = %Request{
      model: System.fetch_env!("ANTHROPIC_MODEL"),
      messages: [
        {:user, "What code did lookup return? Reply with the code only."},
        {:assistant, [call]},
        {:tool_result, "toolu_smoke", "BLUE"}
      ],
      max_tokens: 16,
      tools: [
        %{
          "name" => "lookup",
          "description" => "Find the code",
          "input_schema" => %{"type" => "object"}
        }
      ]
    }

    assert {:ok, %Result{content: [answer], stop_reason: :end_turn}} =
             Anthropic.turn(request,
               api_key: System.fetch_env!("ANTHROPIC_API_KEY"),
               max_retries: 0
             )

    assert String.contains?(answer, "BLUE")
  end
end
