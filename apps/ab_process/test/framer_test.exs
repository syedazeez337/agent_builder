defmodule AB.Process.FramerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Process.Framer

  @bom <<0xEF, 0xBB, 0xBF>>

  property "LF and CRLF records survive arbitrary TCP fragmentation" do
    check all(
            lines <- list_of(binary(min_length: 1, max_length: 48), min_length: 1, max_length: 12),
            cut <- integer(1..13)
          ) do
      lines = Enum.map(lines, &:binary.replace(&1, ["\n", "\r"], "x", [:global]))
      stream = @bom <> Enum.map_join(lines, &(&1 <> "\r\n"))

      chunks =
        stream
        |> :binary.bin_to_list()
        |> Enum.chunk_every(cut)
        |> Enum.map(&:binary.list_to_bin/1)

      assert {Enum.map(lines, &{:line, &1}), ""} == frame(chunks, :lines, 48)
    end
  end

  property "binary forwarding preserves all bytes including NUL and invalid UTF-8" do
    check all(chunks <- list_of(binary(min_length: 1, max_length: 64), max_length: 12)) do
      assert {Enum.map(chunks, &{:data, &1}), ""} == frame(chunks, :bytes, 1)
    end
  end

  test "a CR at the limit may belong to the following LF" do
    assert {[{:line, "abc"}], ""} == frame(["abc\r", "\n"], :lines, 3)
    assert {[], tail} = frame(["abc\r"], :lines, 3)
    assert Framer.finish(tail, :lines, 3) == [{:error, :line_limit}]
    assert Framer.finish(tail, :lines, 4) == [{:line, "abc\r"}]
  end

  test "retains valid JSON before the first bad record in the same chunk" do
    assert {[{:json, %{"x" => nil}}, {:error, :invalid_json}], ""} ==
             frame([~S|{"x":null}| <> "\ninvalid\n{}\n"], :json_lines, 20)

    assert [{:error, :invalid_json}] == Framer.finish(<<255>>, :json_lines, 4)
    assert [{:json, "雪"}] == Framer.finish(~s("雪"), :json_lines, 10)
  end

  test "strips only the leading BOM in line mode, even when split across chunks" do
    assert {[{:line, "abc"}, {:line, @bom <> "x"}], ""} ==
             frame([<<0xEF>>, <<0xBB>>, <<0xBF>> <> "abc\r\n", @bom <> "x\n"], :lines, 4)

    assert {[{:line, @bom <> "x"}], ""} == frame([@bom <> @bom <> "x\n"], :lines, 4)
    assert {[], tail} = frame([<<0xEF>>, <<0>>], :lines, 2)
    assert Framer.finish(tail, :lines, 2) == [{:line, <<0xEF, 0>>}]
  end

  test "many small chunks keep a single long line within its cumulative byte limit" do
    chunk = :binary.copy("x", 16)
    chunks = List.duplicate(chunk, 65_536)
    cap = 1024 * 1024
    assert {[], tail} = frame(chunks, :lines, cap)
    assert Framer.feed("\r\n", :lines, cap, tail) == {[{:line, :binary.copy("x", cap)}], ""}
    assert Framer.feed("x", :lines, cap, tail) == {[{:error, :line_limit}], ""}
  end

  test "strips the leading BOM before decoding JSON and applying the line limit" do
    assert {[{:json, %{}}, {:error, :invalid_json}], ""} ==
             frame([@bom <> "{}\n", @bom <> "{}\n"], :json_lines, 5)

    assert {[{:json, %{}}], ""} == frame([<<0xEF>>, <<0xBB, 0xBF>> <> "{}\n"], :json_lines, 2)
  end

  test "preserves a partial BOM at EOF and all BOM bytes in byte mode" do
    assert {[], prefix} = frame([<<0xEF, 0xBB>>], :lines, 2)
    assert [{:line, <<0xEF, 0xBB>>}] == Framer.finish(prefix, :lines, 2)
    assert {[], ""} == frame([@bom], :lines, 1)
    assert {[{:data, @bom}, {:data, "abc"}], ""} == frame([@bom, "abc"], :bytes, 1)
  end

  defp frame(chunks, format, limit) do
    initial = if format == :bytes, do: "", else: {:start, ""}

    Enum.reduce(chunks, {[], initial}, fn chunk, {seen, tail} ->
      {events, tail} = Framer.feed(chunk, format, limit, tail)
      {seen ++ events, tail}
    end)
  end
end
