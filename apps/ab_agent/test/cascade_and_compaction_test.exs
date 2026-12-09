defmodule AB.Agent.CascadeAndCompactionTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Cascade

  test "Cascade defaults normal turns to :none for cache/cost parity and escalates on errors/loops" do
    base = %{
      "provider" => "failover",
      "adaptive_reasoning" => true,
      "turns" => 0,
      "recent_tools" => [],
      "limits" => %{"max_output_tokens" => 32_768}
    }

    assert {:none, :exec_turn} = Cascade.route(base, :turn)
    assert {:none, :exec_turn} = Cascade.route(%{base | "turns" => 3}, :turn)
    assert Cascade.max_output_tokens(base, :none) == 8_192
    assert Cascade.max_output_tokens(base, :medium) == 32_768

    # Two distinct failures escalate to :low
    r1 = Cascade.record_tool_call([], "shell", %{"command" => "pytest", "args" => ["a"]}, false)
    r2 = Cascade.record_tool_call(r1, "shell", %{"command" => "pytest", "args" => ["b"]}, false)

    assert {:low, :error_recovery} =
             Cascade.route(%{base | "turns" => 4, "recent_tools" => r2}, :turn)

    # Identical failing call twice triggers :medium + loop_nudge
    l1 = Cascade.record_tool_call([], "edit_file", %{"path" => "a.py"}, false)
    l2 = Cascade.record_tool_call(l1, "edit_file", %{"path" => "a.py"}, false)

    assert {:medium, :doom_loop_recovery} =
             Cascade.route(%{base | "turns" => 5, "recent_tools" => l2}, :turn)

    assert is_binary(Cascade.loop_nudge(l2, "edit_file", %{"path" => "a.py"}))
    assert Cascade.loop_nudge(l2, "edit_file", %{"path" => "b.py"}) == nil

    # Freehand mode defaults to constant :low across all normal turns
    freehand = Map.put(base, "mode", "freehand")
    assert {:low, :exec_turn} = Cascade.route(freehand, :turn)
    assert {:low, :exec_turn} = Cascade.route(%{freehand | "turns" => 3}, :turn)
  end

  test "mock provider keeps reasoning_effort nil by default" do
    snap = %{"provider" => "mock", "turns" => 0, "recent_tools" => []}
    assert {nil, :disabled} = Cascade.route(snap, :turn)
  end
end
