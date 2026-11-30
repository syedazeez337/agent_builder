defmodule AB.HTTPC.SSEParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.JSON
  alias AB.HTTPC.SSE.{Event, Parser}

  defp parse_chunks(chunks, opts \\ []) do
    parser = Parser.new(opts)

    result =
      Enum.reduce_while(chunks, {:ok, [], parser}, fn chunk, {:ok, acc, state} ->
        case Parser.feed(state, chunk) do
          {:ok, events, next_state} -> {:cont, {:ok, acc ++ events, next_state}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, events, state} ->
        {:ok, tail, final_state} = Parser.finish(state)
        {:ok, events ++ tail, final_state}

      error ->
        error
    end
  end

  defp split_by_sizes(binary, sizes) do
    do_split(binary, sizes, [])
  end

  defp do_split(<<>>, _sizes, acc), do: Enum.reverse(acc)
  defp do_split(rest, [], acc), do: Enum.reverse([rest | acc])

  defp do_split(bin, [size | rest_sizes], acc) do
    take = min(size, byte_size(bin))
    <<head::binary-size(^take), tail::binary>> = bin
    do_split(tail, rest_sizes, [head | acc])
  end

  describe "WHATWG SSE grammar" do
    test "parses LF, CRLF, and bare CR line endings" do
      input =
        "data: lf\n\n" <>
          "data: crlf\r\n\r\n" <>
          "data: cr\r\r"

      assert {:ok,
              [
                %Event{event: "message", data: "lf"},
                %Event{event: "message", data: "crlf"},
                %Event{event: "message", data: "cr"}
              ], _} = parse_chunks([input])
    end

    test "handles CRLF split across chunk boundaries without extra blank lines" do
      chunks = ["data: line1\r", "\ndata: line2\r", "\n\r", "\n"]

      assert {:ok, [%Event{event: "message", data: "line1\nline2"}], _} = parse_chunks(chunks)
    end

    test "strips UTF-8 BOM even when split across chunks" do
      chunks = [<<0xEF>>, <<0xBB>>, <<0xBF>>, "data: hello\n\n"]
      assert {:ok, [%Event{data: "hello"}], _} = parse_chunks(chunks)
    end

    test "ignores comments and joins multi-line data with single leading space stripped" do
      input =
        ": keep-alive\r\n" <>
          "event: update\r\n" <>
          "id: evt-1\r\n" <>
          "retry: 2500\r\n" <>
          "data: first\r\n" <>
          "data:  second\r\n" <>
          "data:\tthird\r\n" <>
          "data\r\n" <>
          ": mid-event comment\r\n" <>
          "\r\n"

      assert {:ok,
              [
                %Event{
                  event: "update",
                  data: "first\n second\n\tthird\n",
                  id: "evt-1",
                  retry: 2500
                }
              ], final} = parse_chunks([input])

      assert final.comment_count == 2
      assert final.last_event_id == "evt-1"
      assert final.last_retry == 2500
    end

    test "preserves last_event_id across events and ignores ids containing NUL" do
      input =
        "id: 10\ndata: a\n\n" <>
          "id: bad\0id\ndata: b\n\n" <>
          "retry: nope\ndata: c\n\n"

      assert {:ok,
              [
                %Event{id: "10", data: "a", retry: nil},
                %Event{id: "10", data: "b", retry: nil},
                %Event{id: "10", data: "c", retry: nil}
              ], _} = parse_chunks([input])
    end

    test "recognizes SSE error events and decodes JSON payloads via AB.Data.JSON" do
      input =
        "event: error\n" <>
          ~s(data: {"type":"error","error":{"type":"overloaded_error","message":"busy"}}\n\n)

      assert {:ok, [event], _} = parse_chunks([input])
      assert Event.error?(event)

      assert {:ok, %{"type" => "error", "error" => %{"type" => "overloaded_error"}}} =
               Event.decode_json_object(event)
    end

    test "reassembles partial tool-call JSON arguments across chunked SSE deltas" do
      part1 =
        ~s({"type":"content_block_delta","delta":) <>
          ~s({"type":"input_json_delta","partial_json":"{\\"path\\":\\"/tmp/)

      part2 = ~s(a.ex\\",\\"line\\":"}})

      part3 =
        ~s({"type":"content_block_delta","delta":) <>
          ~s({"type":"input_json_delta","partial_json":"42}"}})

      chunks = [
        "event: content_block_delta\n",
        "data: " <> part1,
        part2 <> "\n\n",
        "event: content_block_delta\n",
        "data: " <> part3 <> "\n\n"
      ]

      assert {:ok, events, _} = parse_chunks(chunks)
      assert length(events) == 2

      assembled =
        Enum.map_join(events, "", fn event ->
          {:ok, %{"delta" => %{"partial_json" => part}}} = Event.decode_json(event)
          part
        end)

      assert {:ok, %{"path" => "/tmp/a.ex", "line" => 42}} = JSON.decode(assembled)
    end

    test "handles multi-byte UTF-8 split across chunks and rejects invalid UTF-8 (W9)" do
      utf8_line = "data: café 日本語\n\n"
      byte_chunks = for <<byte::binary-size(1) <- utf8_line>>, do: byte
      assert {:ok, [%Event{data: "café 日本語"}], _} = parse_chunks(byte_chunks)

      assert {:error, :invalid_utf8} = parse_chunks(["data: ", <<0xFF, 0xFE>>, "\n\n"])

      # Valid event preceding invalid UTF-8 in the same chunk is preserved via feed_partial/2.
      parser = Parser.new()

      assert {:error, :invalid_utf8, [%Event{data: "before"}]} =
               Parser.feed_partial(parser, "data: before\n\ndata: " <> <<0xFF, 0xFE>> <> "\n\n")
    end

    test "enforces max_line_bytes and max_event_bytes limits including event names and IDs (W9)" do
      long_line = "data: " <> String.duplicate("a", 14) <> "\n\n"
      assert {:error, {:line_too_long, 20, 10}} = parse_chunks([long_line], max_line_bytes: 10)

      assert {:error, {:event_too_large, 11, 10}} =
               parse_chunks(["data: 12345\ndata: 67890\n\n"], max_event_bytes: 10)

      assert {:error, {:event_too_large, 11, 10}} =
               parse_chunks(["event: 0123456789\ndata: x\n\n"], max_event_bytes: 10)

      assert {:error, {:event_too_large, 11, 10}} =
               parse_chunks(["id: 0123456789\ndata: x\n\n"], max_event_bytes: 10)

      assert {:error, {:event_too_large, 12, 10}} =
               parse_chunks(["event: 123456\nid: 123456\ndata: x\n\n"], max_event_bytes: 10)
    end

    test "discards incomplete trailing event at EOF per WHATWG spec" do
      parser = Parser.new()
      assert {:ok, [], parser} = Parser.feed(parser, "data: partial\n")
      assert Parser.has_pending?(parser)
      assert {:ok, [], final} = Parser.finish(parser)
      refute Parser.has_pending?(final)
    end
  end

  describe "property tests (StreamData)" do
    defp sse_text_gen do
      StreamData.string(:utf8, min_length: 0, max_length: 24)
      |> StreamData.map(fn s ->
        s
        |> String.replace("\r", "")
        |> String.replace("\n", "")
        |> String.replace(<<0>>, "")
      end)
    end

    defp sse_event_block_gen do
      gen all(
            eol <- StreamData.member_of(["\n", "\r\n", "\r"]),
            comment <- StreamData.one_of([StreamData.constant(nil), sse_text_gen()]),
            event_type <- StreamData.one_of([StreamData.constant(nil), sse_text_gen()]),
            data_lines <- StreamData.list_of(sse_text_gen(), min_length: 1, max_length: 4)
          ) do
        comment_part = if comment, do: ":" <> comment <> eol, else: ""
        event_part = if event_type, do: "event: " <> event_type <> eol, else: ""
        data_part = Enum.map_join(data_lines, "", fn line -> "data: " <> line <> eol end)
        comment_part <> event_part <> data_part <> eol
      end
    end

    property "arbitrary chunking yields identical events to single-chunk parsing" do
      check all(
              bom <- StreamData.member_of(["", <<0xEF, 0xBB, 0xBF>>]),
              blocks <- StreamData.list_of(sse_event_block_gen(), min_length: 0, max_length: 6),
              split_sizes <-
                StreamData.list_of(StreamData.integer(1..11), min_length: 1, max_length: 40)
            ) do
        full = bom <> Enum.join(blocks, "")
        chunks = split_by_sizes(full, split_sizes)

        assert {:ok, single_events, _} = parse_chunks([full])
        assert {:ok, split_events, _} = parse_chunks(chunks)
        assert split_events == single_events
      end
    end

    property "1-byte chunking matches full-buffer parsing across line endings and UTF-8" do
      blocks_gen = StreamData.list_of(sse_event_block_gen(), min_length: 1, max_length: 4)

      check all(blocks <- blocks_gen) do
        full = Enum.join(blocks, "")
        one_byte_chunks = for <<b::binary-size(1) <- full>>, do: b

        assert {:ok, expected, _} = parse_chunks([full])
        assert {:ok, actual, _} = parse_chunks(one_byte_chunks)
        assert actual == expected
      end
    end

    property "oversized retry: values are ignored without bignum allocation and valid ones parse" do
      check all(
              digits <- StreamData.integer(1..64),
              digit <- StreamData.member_of(["1", "2", "5", "9"])
            ) do
        raw = String.duplicate(digit, digits)
        {:ok, [event], _parser} = Parser.feed(Parser.new(), "retry: #{raw}\ndata: ok\n\n")

        if digits > 12 do
          assert event.retry == nil
        else
          assert event.retry == String.to_integer(raw)
        end
      end
    end

    property "has_pending?/1 reports true whenever retry: or trailing CR is buffered" do
      check all(ms <- StreamData.integer(0..60_000)) do
        {:ok, [], p1} = Parser.feed(Parser.new(), "retry: #{ms}\n")
        assert Parser.has_pending?(p1)

        {:ok, [], p2} = Parser.feed(Parser.new(), "\r")
        assert Parser.has_pending?(p2)
      end
    end
  end
end
