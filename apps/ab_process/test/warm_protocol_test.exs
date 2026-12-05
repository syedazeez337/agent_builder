defmodule AB.Process.WarmProtocolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Process.{Transport, WarmProtocol}

  property "replies from a previous generation are rejected" do
    check all(
            sequence <- integer(1..999_999_999_999_999_999),
            status <- integer(0..4_294_967_295)
          ) do
      generation = Transport.id()
      stale = Transport.id()
      id = Transport.id()

      assert WarmProtocol.reply("1 #{generation} PONG #{sequence}", generation) ==
               {:pong, sequence}

      assert WarmProtocol.reply("1 #{generation} DONE #{id} #{status}", generation) ==
               {:exit, id, status}

      assert :invalid == WarmProtocol.reply("1 #{stale} PONG #{sequence}", generation)
      assert :invalid == WarmProtocol.reply("1 #{stale} DONE #{id} #{status}", generation)
    end
  end

  property "binary garbage and oversized frames cannot impersonate control events" do
    generation = Transport.id()

    check all(data <- binary(max_length: 300)) do
      assert :invalid == WarmProtocol.reply(<<0, data::binary>>, generation)
      assert :invalid == WarmProtocol.reply("1 #{generation} READY\n" <> data, generation)

      assert :invalid ==
               WarmProtocol.reply(
                 "1 #{generation} PONG " <> String.duplicate("1", 128),
                 generation
               )
    end
  end

  test "valid frames have explicit job and session shapes" do
    generation = Transport.id()
    id = Transport.id()

    assert IO.iodata_to_binary(WarmProtocol.command(generation, 1, "PROBE")) ==
             "1 #{generation} 1 PROBE\n"

    assert :ready == WarmProtocol.reply("1 #{generation} READY", generation)
    assert {:input, ^id} = WarmProtocol.reply("1 #{generation} INPUT #{id}", generation)

    assert {:created, ^id, 100} =
             WarmProtocol.reply("1 #{generation} CREATED #{id} 100", generation)

    assert {:failed, ^id} = WarmProtocol.reply("1 #{generation} DONE #{id} FAILED", generation)
    assert :invalid == WarmProtocol.reply("1 #{generation} DONE #{id} -1", generation)
    assert :invalid == WarmProtocol.reply("2 #{generation} READY", generation)
    assert :invalid == WarmProtocol.reply("1 #{generation} INPUT 123", generation)
  end
end
