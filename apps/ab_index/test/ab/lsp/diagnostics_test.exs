defmodule AB.LSP.DiagnosticsTest do
  use ExUnit.Case, async: true

  alias AB.LSP.Diagnostics

  test "detects Elixir syntax errors in-process and returns clean list on valid code" do
    assert {:ok, []} =
             Diagnostics.check_file("lib/ok.ex", "defmodule Ok do\n  def x, do: 1\nend\n")

    assert {:ok, [%{file: "lib/bad.ex", severity: :error, line: line}]} =
             Diagnostics.check_file("lib/bad.ex", "defmodule Bad do\n  def x, do: (\nend\n")

    assert is_integer(line) and line >= 1

    formatted =
      Diagnostics.format_errors([
        %{file: "lib/bad.ex", line: line, severity: :error, message: "syntax error"}
      ])

    assert formatted =~ "lib/bad.ex:#{line} [error]:"
  end

  test "caps error formatting at 10 errors and filters out warnings" do
    diags =
      for i <- 1..25 do
        %{
          file: "a.ex",
          line: i,
          severity: if(rem(i, 2) == 0, do: :warning, else: :error),
          message: "err #{i}"
        }
      end

    formatted = Diagnostics.format_errors(diags)
    lines = String.split(formatted, "\n", trim: true)
    assert length(lines) == 10
    refute formatted =~ "[warning]"
  end
end
