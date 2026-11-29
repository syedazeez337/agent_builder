defmodule AB.Provider.LiveSmokeTest do
  use ExUnit.Case, async: true

  alias AB.Provider.{Error, Result, Usage}
  alias AB.Provider.Test.LiveSmoke

  test "accepts a token-limit stop with the answer and usage without a cost" do
    for cost <- [nil, 0] do
      result = %Result{
        stop_reason: :max_tokens,
        content: ["BL", "UE"],
        target: :numes,
        usage: %Usage{input_tokens: 14, output_tokens: 256, provider_reported_cost: cost}
      }

      assert :numes == LiveSmoke.assert_turn!(fn -> {:ok, result} end)
    end
  end

  test "reports safe diagnostics for missing usage or text and for gateway errors" do
    missing_usage = %Result{stop_reason: :end_turn, content: ["BLUE"]}

    failure =
      assert_raise ExUnit.AssertionError, fn ->
        LiveSmoke.assert_turn!(fn -> {:ok, missing_usage} end)
      end

    assert failure.message =~ "cost_present: false"
    assert failure.message =~ "input_tokens: nil"
    assert failure.message =~ "output_tokens: nil"

    result = %Result{
      stop_reason: :max_tokens,
      content: ["private text", %{"arguments" => %{"private" => "sk-test-fixture"}}],
      usage: %Usage{input_tokens: 14, output_tokens: 256, provider_reported_cost: 0}
    }

    failure =
      assert_raise ExUnit.AssertionError, fn ->
        LiveSmoke.assert_turn!(fn -> {:ok, result} end)
      end

    assert failure.message =~ "stop_reason: :max_tokens"
    assert failure.message =~ "content_part_count: 2"
    assert failure.message =~ "content_part_kinds: [:text, :tool_use]"
    assert failure.message =~ "cost_present: true"
    assert failure.message =~ "input_tokens: 14"
    assert failure.message =~ "output_tokens: 256"
    refute failure.message =~ "private"
    refute failure.message =~ "sk-test-fixture"

    error = %Error{type: :authentication, status: 401, reason: :http_status}

    failure =
      assert_raise ExUnit.AssertionError, fn ->
        LiveSmoke.assert_turn!(fn -> {:error, error} end)
      end

    assert failure.message =~ "type: :authentication"
    assert failure.message =~ "status: 401"
    assert failure.message =~ "reason: :http_status"
    assert failure.message =~ "message:"
  end
end
