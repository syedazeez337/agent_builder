defmodule AB.Tools.Native.HashlineTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Tools.Native.Hashline

  property "line_hash is always 2 lowercase hex chars and format_lines round-trips anchors" do
    line_gen = map(string(:printable, max_length: 80), &String.replace(&1, ["\r", "\n"], " "))

    check all(lines <- list_of(line_gen, min_length: 1, max_length: 20)) do
      formatted = Hashline.format_lines(lines, 1)
      out_lines = String.split(formatted, "\n")
      assert length(out_lines) == length(lines)

      Enum.with_index(lines, 1)
      |> Enum.each(fn {line, idx} ->
        h = Hashline.line_hash(line)
        assert String.match?(h, ~r/\A[0-9a-f]{2}\z/)
        assert {:ok, {^idx, ^h}} = Hashline.parse_anchor("#{idx}:#{h}")
      end)
    end
  end

  test "apply_edit replaces inclusive range when anchors match and rejects stale anchors" do
    lines = ["def foo():", "    x = 1", "    return x"]
    s_anchor = "2:#{Hashline.line_hash("    x = 1")}"
    e_anchor = "3:#{Hashline.line_hash("    return x")}"

    assert {:ok, ["def foo():", "    return 42"]} =
             Hashline.apply_edit(lines, s_anchor, e_anchor, ["    return 42"])

    assert {:error, {:stale_anchor, 2, "ff", _actual}} =
             Hashline.apply_edit(lines, "2:ff", e_anchor, ["    return 42"])
  end
end
