defmodule AB.Tools.Native.LinesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias AB.Tools.Native.Lines

  test "detects line endings accurately" do
    assert Lines.detect_line_ending("") == :none
    assert Lines.detect_line_ending("single line") == :none
    assert Lines.detect_line_ending("a\nb\n") == :lf
    assert Lines.detect_line_ending("a\r\nb\r\n") == :crlf
    assert Lines.detect_line_ending("a\r\nb\n") == :mixed
  end

  test "slices 1-based inclusive line ranges and handles empty files" do
    assert {:ok, %{content: "", start_line: 0, end_line: 0, total_lines: 0}} =
             Lines.slice("", nil, nil)

    assert {:error, :line_out_of_range} = Lines.slice("", 2, nil)

    text = "one\r\ntwo\r\nthree\r\n"

    assert {:ok, %{content: "two\r\nthree\r\n", start_line: 2, end_line: 3, total_lines: 3}} =
             Lines.slice(text, 2, 3)

    assert {:error, :invalid_line_range} = Lines.slice(text, 3, 2)
    assert {:error, :line_out_of_range} = Lines.slice(text, 4, 5)
  end

  test "replace_string preserves CRLF and never splits CRLF delimiters" do
    original = "alpha\r\nbeta\r\ngamma\r\n"

    assert {:ok, updated, 1} =
             Lines.replace_string(original, "alpha\nbeta", "alpha\nBETA\nextra", false)

    assert updated == "alpha\r\nBETA\r\nextra\r\ngamma\r\n"
    assert Lines.detect_line_ending(updated) == :crlf

    # Delimiter-only LF edit on a CRLF file must not produce "\r\r\n".
    assert {:ok, "a\r\n", 1} = Lines.replace_string("a\r\n", "\n", "\n", false)

    assert {:ok, "a\r\n\r\nb\r\n\r\n", 2} =
             Lines.replace_string("a\r\nb\r\n", "\n", "\n\n", true)

    # Mixed-ending file must also preserve CRLF pairs without leaving a bare CR.
    assert {:ok, "a\r\nb", 1} = Lines.replace_string("a\r\nb\n", "\n", "", true)
  end

  test "replace_string bounds projected output size and match count incrementally" do
    repetitive = String.duplicate("a", 1_000)
    big_replacement = String.duplicate("b", 100)

    assert {:error, :file_too_large} =
             Lines.replace_string(repetitive, "a", big_replacement, true, 10_000)

    many = String.duplicate("a", 12_000)
    assert {:error, :too_many_matches} = Lines.replace_string(many, "a", "", true, 100_000)
  end

  test "replace_line_range preserves CRLF and trailing newline absence" do
    crlf_with_trail = "l1\r\nl2\r\nl3\r\n"
    assert {:ok, updated, 1} = Lines.replace_line_range(crlf_with_trail, 2, 2, "L2A\nL2B")
    assert updated == "l1\r\nL2A\r\nL2B\r\nl3\r\n"

    crlf_no_trail = "l1\r\nl2\r\nl3"
    assert {:ok, updated_no_trail, 1} = Lines.replace_line_range(crlf_no_trail, 3, 3, "L3")
    assert updated_no_trail == "l1\r\nl2\r\nL3"
  end

  property "split_lines round-trips every UTF-8 string verbatim" do
    check all(text <- string(:printable, max_length: 200)) do
      rebuilt =
        text
        |> Lines.split_lines()
        |> Enum.map(fn {body, ending} -> [body, ending] end)
        |> IO.iodata_to_binary()

      assert rebuilt == text
    end
  end

  property "snapshot_tag verifies identical bytes and rejects same-length in-place mutation" do
    check all(
            bytes <- binary(min_length: 1, max_length: 256),
            idx <- integer(0..(byte_size(bytes) - 1))
          ) do
      tag = Lines.snapshot_tag(bytes)
      assert :ok == Lines.verify_snapshot(bytes, tag)

      prefix = binary_part(bytes, 0, idx)
      orig_byte = :binary.at(bytes, idx)
      suffix = binary_part(bytes, idx + 1, byte_size(bytes) - idx - 1)
      mutated = <<prefix::binary, bxor(orig_byte, 1)::8, suffix::binary>>

      assert byte_size(mutated) == byte_size(bytes)
      assert mutated != bytes
      assert {:error, :stale_snapshot} == Lines.verify_snapshot(mutated, tag)
    end
  end

  property "replace_line_range preserves CRLF across generated files" do
    line_gen = string(:alphanumeric, min_length: 1, max_length: 20)

    check all(
            lines <- list_of(line_gen, min_length: 2, max_length: 10),
            replacement <- line_gen,
            idx <- integer(1..length(lines))
          ) do
      original = Enum.join(lines, "\r\n") <> "\r\n"
      assert {:ok, updated, 1} = Lines.replace_line_range(original, idx, idx, replacement)
      assert Lines.detect_line_ending(updated) == :crlf
    end
  end
end
