defmodule AB.Agent.SubagentAndCacheTest do
  use ExUnit.Case, async: true

  alias AB.Agent.{PrefixCache, Subagent}
  alias AB.Provider.Usage

  test "#121: Explore and TestRunner subagents isolate context, bound output, and forbid write tools" do
    assert Subagent.tool_allowed?(:explore, "read_file")
    assert Subagent.tool_allowed?(:explore, "search")
    refute Subagent.tool_allowed?(:explore, "edit_file")
    refute Subagent.tool_allowed?(:explore, "shell")

    assert Subagent.tool_allowed?(:test_runner, "shell")
    refute Subagent.tool_allowed?(:test_runner, "edit_file")
    refute Subagent.tool_allowed?(:test_runner, "forge_merge")

    # Bounded summary truncation
    assert {:ok, res} =
             Subagent.run("Find gate modules",
               preset: :explore,
               max_summary_bytes: 16,
               runner: fn _ctx -> {:ok, String.duplicate("x", 100)} end
             )

    assert res.truncated? == true
    assert byte_size(res.summary) == 16

    # Subagent crash does not crash caller (W1)
    assert {:error, {:subagent_crashed, _}} =
             Subagent.run("Crash test",
               preset: :explore,
               runner: fn _ctx -> exit(:boom) end
             )

    # Subagent timeout returns {:error, :timeout} (B8)
    assert {:error, :timeout} =
             Subagent.run("Timeout test",
               preset: :test_runner,
               timeout_ms: 40,
               runner: fn _ctx ->
                 receive do
                 after
                   500 -> {:ok, "late"}
                 end
               end
             )
  end

  test "#122: PrefixCache detects append-only stability vs prefix mutation, and Usage computes cache_hit_ratio" do
    sys = "You are a coding agent."
    tools = [%{"name" => "read_file"}]
    m1 = [%{"role" => "user", "content" => "hi"}]
    m2 = m1 ++ [%{"role" => "assistant", "content" => "hello"}]

    mutated = [
      %{"role" => "user", "content" => "HI"},
      %{"role" => "assistant", "content" => "hello"}
    ]

    assert PrefixCache.prefix_stable?(sys, tools, m1, sys, tools, m2)
    refute PrefixCache.prefix_stable?(sys, tools, m1, sys, tools, mutated)
    refute PrefixCache.prefix_stable?(sys, tools, m1, sys <> " extra", tools, m2)

    {:ok, usage} =
      Usage.update(nil, %{input_tokens: 200, cache_read_tokens: 800, output_tokens: 50}, nil)

    assert Usage.total_input_tokens(usage) == 1_000
    assert_in_delta Usage.cache_hit_ratio(usage), 0.8, 1.0e-6
  end
end
