defmodule AB.Agent.ObservationTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Observation
  alias AB.Provider.Usage

  test "clean_shell_output strips ANSI codes and collapses verbose pytest progress lines" do
    noisy =
      "\e[32m" <>
        String.duplicate(".", 60) <>
        " [ 50%]\n" <>
        String.duplicate(".", 60) <>
        " [100%]\n" <>
        String.duplicate("x", 2100) <>
        "\nFAILED tests/test_foo.py::test_bar - AssertionError\e[0m"

    cleaned = Observation.clean_shell_output(noisy)
    refute cleaned =~ "\e["
    refute cleaned =~ "[ 50%]"
    assert cleaned =~ "FAILED tests/test_foo.py::test_bar"
  end

  test "format_grouped_matches groups matches by file path" do
    matches = [
      %{"path" => "lib/a.ex", "line" => 10, "text" => "def foo"},
      %{"path" => "lib/a.ex", "line" => 20, "text" => "def bar"},
      %{"path" => "lib/b.ex", "line" => 5, "text" => "def baz"}
    ]

    formatted = Observation.format_grouped_matches(matches)
    assert formatted == "lib/a.ex\n  10: def foo\n  20: def bar\nlib/b.ex\n  5: def baz"
  end

  test "Usage tracks optional reasoning_tokens without inventing zero when absent" do
    assert {:ok, u1} = Usage.update(nil, %{input_tokens: 100, output_tokens: 50}, nil)
    assert u1.reasoning_tokens == nil

    assert {:ok, u2} =
             Usage.update(nil, %{input_tokens: 100, output_tokens: 50, reasoning_tokens: 30}, nil)

    assert u2.reasoning_tokens == 30
  end
end
