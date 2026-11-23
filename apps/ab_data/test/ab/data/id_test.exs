defmodule AB.Data.IDTest do
  use ExUnit.Case, async: true

  alias AB.Data.ID

  describe "new/1 and parse/1" do
    test "generates valid RFC 9562 UUIDv7 strings with and without prefixes" do
      assert {:ok, id} = ID.new()
      assert byte_size(id) == 36
      assert ID.valid?(id)
      assert ID.valid?(id, nil)
      refute ID.valid?(id, "run")

      assert {:ok, parsed} = ID.parse(id)
      assert parsed.prefix == nil
      assert parsed.version == 7
      assert parsed.variant == :rfc9562
      assert byte_size(parsed.raw) == 16
      assert {:ok, parsed.timestamp_ms} == ID.timestamp_ms(id)

      assert {:ok, run_id} = ID.new("run")
      assert String.starts_with?(run_id, "run_")
      assert ID.valid?(run_id)
      assert ID.valid?(run_id, "run")
      refute ID.valid?(run_id, "evt")
      assert {:ok, %{prefix: "run", version: 7}} = ID.parse(run_id)
    end

    test "preserves strict monotonic lexicographic order within the same millisecond" do
      gen = ID.new_generator()
      ts = 1_760_000_000_000

      ids =
        for _ <- 1..500 do
          ID.new!(generator: gen, timestamp_ms: ts)
        end

      assert ids == Enum.sort(ids)
      assert length(Enum.uniq(ids)) == 500
    end

    test "advances timestamp by 1 ms when 12-bit counter saturates within one millisecond" do
      gen = ID.new_generator()
      ts = 1_760_000_000_100

      ids =
        for _ <- 1..4_200 do
          ID.new!(generator: gen, timestamp_ms: ts)
        end

      assert ids == Enum.sort(ids)
      assert length(Enum.uniq(ids)) == 4_200

      {:ok, last_ts} = ID.timestamp_ms(List.last(ids))
      assert last_ts > ts
    end

    test "stays strictly monotonic when wall clock moves backward and compares mixed prefixes" do
      gen = ID.new_generator()

      id1 = ID.new!(generator: gen, prefix: "run", timestamp_ms: 1_760_000_010_000)
      id2 = ID.new!(generator: gen, prefix: "evt", timestamp_ms: 1_760_000_000_000)
      id3 = ID.new!(generator: gen, prefix: "run", timestamp_ms: 1_759_000_000_000)
      id4 = ID.new!(generator: gen, prefix: "evt", timestamp_ms: 1_760_000_020_000)

      assert {:ok, :lt} = ID.compare(id1, id2)
      assert {:ok, :lt} = ID.compare(id2, id3)
      assert {:ok, :lt} = ID.compare(id3, id4)
      assert {:ok, :gt} = ID.compare(id4, id3)
      assert {:ok, :eq} = ID.compare(id1, id1)
    end

    test "concurrent generation across tasks produces unique, valid IDs" do
      gen = ID.new_generator()

      ids =
        1..20
        |> Task.async_stream(
          fn _ ->
            for _ <- 1..50, do: ID.new!(generator: gen, prefix: "evt")
          end,
          max_concurrency: 20,
          ordered: false
        )
        |> Enum.flat_map(fn {:ok, batch} -> batch end)

      assert length(ids) == 1_000
      assert length(Enum.uniq(ids)) == 1_000
      assert Enum.all?(ids, &ID.valid?(&1, "evt"))
    end

    test "requires isolated generator for injected timestamp and enforces overflow" do
      assert {:error, :timestamp_requires_generator} = ID.new(timestamp_ms: 1_000)
      assert {:error, :timestamp_requires_generator} = ID.new(timestamp_ms: 0xFFFF_FFFF_FFFF)
      assert {:error, :invalid_generator} = ID.new(timestamp_ms: 0xFFFF_FFFF_FFFF, generator: nil)

      assert {:error, :invalid_generator} =
               ID.new(timestamp_ms: 0xFFFF_FFFF_FFFF, generator: false)

      assert {:error, :invalid_generator} = ID.new(generator: nil)
      assert {:error, :invalid_generator} = ID.new(generator: false)

      # Failed nil/false generator calls must never advance the shared default clock.
      assert {:ok, ordinary_id} = ID.new()
      assert {:ok, ordinary_ts} = ID.timestamp_ms(ordinary_id)
      assert ordinary_ts < 0xFFFF_FFFF_FFFF

      gen = ID.new_generator()
      assert {:ok, id_zero} = ID.new(generator: gen, timestamp_ms: 0)
      assert {:ok, 0} = ID.timestamp_ms(id_zero)

      assert {:error, :invalid_timestamp} = ID.new(generator: gen, timestamp_ms: -1)

      assert {:error, :invalid_timestamp} =
               ID.new(generator: gen, timestamp_ms: 0x1_0000_0000_0000)

      # Exhaust the 12-bit counter at the maximum 48-bit timestamp.
      ceiling_gen = ID.new_generator()
      max_ts = 0xFFFF_FFFF_FFFF

      overflow =
        Enum.reduce_while(1..4_097, :ok, fn _i, _acc ->
          case ID.new(generator: ceiling_gen, timestamp_ms: max_ts) do
            {:ok, _id} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      assert overflow == {:error, :timestamp_overflow}

      assert {:error, :invalid_prefix} = ID.new(prefix: "")
      assert {:error, :invalid_prefix} = ID.new(prefix: "Run")
      assert {:error, :invalid_prefix} = ID.new(prefix: "1bad")
      assert {:error, :invalid_prefix} = ID.new(prefix: "bad_prefix")
      assert {:error, :invalid_prefix} = ID.new(prefix: "abcdefghijklmnopq")
      assert {:error, :invalid_generator} = ID.new(generator: :not_a_gen)

      assert_raise ArgumentError, ~r/could not generate ID/, fn ->
        ID.new!(prefix: "INVALID")
      end
    end

    test "rejects malformed, uppercase, wrong-version, and wrong-variant UUIDs" do
      {:ok, valid} = ID.new()
      assert {:error, :invalid_id} = ID.parse(String.upcase(valid))
      assert {:error, :invalid_id} = ID.parse("not-a-uuid")
      assert {:error, :invalid_id} = ID.parse(nil)
      assert {:error, :invalid_id} = ID.parse("BAD_" <> valid)

      # UUIDv4 (version nibble is 4 instead of 7).
      v4 = "019354a0-7c12-4001-8f4e-2b1c9d0e4f5a"
      assert {:error, :invalid_id} = ID.parse(v4)

      # Invalid variant nibble (first hex of group 4 is 0 instead of 8..b).
      bad_variant = "019354a0-7c12-7001-0f4e-2b1c9d0e4f5a"
      assert {:error, :invalid_id} = ID.parse(bad_variant)

      assert {:error, :invalid_id} = ID.compare(valid, v4)
    end
  end
end
