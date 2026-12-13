defmodule AB.Agent.CompletionTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Completion

  test "accepts when disabled or no tools executed" do
    assert :accept = Completion.evaluate(Completion.initial(false), 60_000)
    assert :accept = Completion.evaluate(Completion.initial(true), 60_000)
  end

  test "intercepts premature completion after a failed tool call and bounds to 1 nudge" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("bash", false)

    assert {:verify, updated, nudge} = Completion.evaluate(state, 60_000)
    assert nudge =~ "last tool call failed"
    assert updated["nudges"] == 1

    # Second attempt is accepted so we never loop infinitely.
    assert :accept = Completion.evaluate(updated, 60_000)
  end

  test "intercepts unverified file mutation and accepts after fresh verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)

    assert {:verify, _updated, nudge} = Completion.evaluate(mutated, 60_000)
    assert nudge =~ "modified files without running a fresh verification"

    verified = Completion.record_tool(mutated, "bash", true)
    assert :accept = Completion.evaluate(verified, 60_000)
  end

  test "invalidates earlier verification when a later edit occurs" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)
      |> Completion.record_tool("bash", true)
      |> Completion.record_tool("write_file", true)

    assert {:verify, _, _} = Completion.evaluate(state, 60_000)
  end

  test "respects low remaining wall-time deadline" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("bash", false)

    assert :accept = Completion.evaluate(state, 10_000)
  end

  test "read_file, search, and background bash do not count as post-mutation verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)

    after_read = Completion.record_tool(mutated, "read_file", true, %{"path" => "a.ex"})
    assert {:verify, _, _} = Completion.evaluate(after_read, 60_000)

    after_search = Completion.record_tool(mutated, "search", true, %{"query" => "foo"})
    assert {:verify, _, _} = Completion.evaluate(after_search, 60_000)

    after_bg =
      Completion.record_tool(mutated, "bash", true, %{"command" => "pytest", "background" => true})

    assert {:verify, _, _} = Completion.evaluate(after_bg, 60_000)

    after_verify = Completion.record_tool(mutated, "bash", true, %{"command" => "pytest"}, 0)
    assert :accept = Completion.evaluate(after_verify, 60_000)
  end
end
