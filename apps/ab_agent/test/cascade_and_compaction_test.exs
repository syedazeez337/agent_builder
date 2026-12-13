defmodule AB.Agent.CascadeAndCompactionTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Cascade

  test "Cascade defaults normal turns to :low on openrouter/freehand and :none on generic gateways, escalating on errors/loops" do
    base = %{
      "provider" => "failover",
      "adaptive_reasoning" => true,
      "turns" => 0,
      "recent_tools" => [],
      "limits" => %{"max_output_tokens" => 32_768}
    }

    assert {:none, :exec_turn} = Cascade.route(base, :turn)
    assert {:none, :exec_turn} = Cascade.route(%{base | "turns" => 3}, :turn)

    openrouter_base = Map.put(base, "failover_models", %{"openrouter" => "deepseek/v4"})
    assert {:low, :exec_turn} = Cascade.route(openrouter_base, :turn)
    assert {:low, :exec_turn} = Cascade.route(%{openrouter_base | "turns" => 3}, :turn)
    assert Cascade.max_output_tokens(base, :none) == 32_768
    assert Cascade.max_output_tokens(base, :medium) == 32_768

    # Two distinct failures escalate to :medium
    r1 = Cascade.record_tool_call([], "bash", %{"command" => "pytest a"}, false)
    r2 = Cascade.record_tool_call(r1, "bash", %{"command" => "pytest b"}, false)

    assert {:medium, :error_recovery} =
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

  test "adaptive reasoning_effort routes initial diagnosis and errors to :low and routine turns to :minimal" do
    snap = %{
      "provider" => "openai_compatible",
      "reasoning_effort" => "adaptive",
      "turns" => 0,
      "recent_tools" => []
    }

    assert {:low, :initial_diagnosis} = Cascade.route(snap, :turn)
    assert {:minimal, :exec_turn} = Cascade.route(%{snap | "turns" => 2}, :turn)

    failed = Cascade.record_tool_call([], "edit_file", %{"path" => "a.py"}, false)

    assert {:low, :single_error_recovery} =
             Cascade.route(%{snap | "turns" => 3, "recent_tools" => failed}, :turn)
  end
end
