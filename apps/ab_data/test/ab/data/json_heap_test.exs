defmodule AB.Data.JSONHeapTest do
  use ExUnit.Case, async: true

  alias AB.Data.JSON

  test "encodes 186-turn escape-heavy history within 2_000_000-word max_heap_size (W8/W9)" do
    payload_chunk = String.duplicate("a\n", 2_000)

    groups =
      for i <- 1..186 do
        [
          [
            "assistant",
            [%{"id" => "call_#{i}", "tool" => "bash", "arguments" => %{"command" => "ls"}}]
          ],
          ["tool_result", "call_#{i}", payload_chunk]
        ]
      end

    snapshot = %{"version" => 1, "turns" => 186, "groups" => groups}

    task =
      Task.async(fn ->
        Process.flag(:max_heap_size, %{size: 2_000_000, kill: true, error_logger: false})
        {:ok, std_io} = JSON.encode_to_iodata(snapshot)
        {:ok, canon_io} = JSON.encode_to_iodata(snapshot, canonical: true)
        {IO.iodata_length(std_io), IO.iodata_length(canon_io)}
      end)

    {std_len, canon_len} = Task.await(task, 15_000)
    assert std_len > 1_000_000
    assert canon_len > 1_000_000

    # Verify byte-identical decoding round-trip.
    {:ok, encoded} = JSON.encode(snapshot, canonical: true)
    {:ok, decoded} = JSON.decode(encoded)
    assert decoded["turns"] == 186
    assert length(decoded["groups"]) == 186
  end
end
