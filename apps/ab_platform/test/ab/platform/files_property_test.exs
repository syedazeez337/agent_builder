defmodule AB.Platform.FilesPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  @moduletag capture_log: true

  alias AB.Platform.Files
  alias AB.Platform.Files.Adapter

  @tag :tmp_dir
  property "mutable and immutable writes round-trip binary and iodata payloads", %{tmp_dir: root} do
    check all(
            name <- filename(),
            original <- binary(max_length: 1024),
            replacement <- binary(max_length: 1024),
            max_runs: 35
          ) do
      mutable = Path.join(root, "mutable-#{name}")
      immutable = Path.join(root, "immutable-#{name}")

      try do
        assert {:ok, ^mutable} = Files.write(mutable, original)
        assert {:ok, ^original} = Files.read(mutable)
        assert {:ok, ^mutable} = Files.write(mutable, as_iodata(replacement))
        assert {:ok, ^replacement} = Files.read(mutable)
        assert {:ok, ^immutable} = Files.write_new(immutable, as_iodata(original))
        assert {:error, :eexist} = Files.write_new(immutable, replacement)
        assert {:ok, ^original} = Files.read(immutable)

        assert Enum.sort(Enum.map(File.ls!(root), &String.normalize(&1, :nfc))) ==
                 ["immutable-#{name}", "mutable-#{name}"]
      after
        File.rm(mutable)
        File.rm(immutable)
      end
    end
  end

  property "Windows lock retries stop at the requested attempt and delay limits" do
    path = Path.join(File.cwd!(), "locked")

    check all(
            retries <- integer(0..8),
            start_delay <- integer(0..250),
            reason <- member_of([:eacces, :ebusy])
          ) do
      reference = make_ref()

      adapter = %Adapter{
        os_family: fn -> :windows end,
        read: fn ^path ->
          send(self(), {reference, :read})
          {:error, reason}
        end,
        sleep: fn delay ->
          send(self(), {reference, :delay, delay})
          :ok
        end
      }

      assert {:error, ^reason} =
               Files.read(path, adapter: adapter, retries: retries, delay_ms: start_delay)

      assert_received {^reference, :read}

      for attempt <- 0..(retries - 1)//1 do
        expected = min(250, start_delay * Integer.pow(2, attempt))
        assert_received {^reference, :delay, actual}
        assert actual == expected
        assert_received {^reference, :read}
      end

      refute_received {^reference, :read}
      refute_received {^reference, :delay, _}
    end
  end

  defp filename do
    ["a", "B", "1", "-", "_", "é", "中", " ", "&", "(", ")", "%", "!", "$", "'"]
    |> member_of()
    |> list_of(min_length: 1, max_length: 12)
    |> map(&("x" <> Enum.join(&1) <> " x"))
  end

  defp as_iodata(payload) do
    {left, right} = :erlang.split_binary(payload, div(byte_size(payload), 2))
    [[], left, [[], right]]
  end
end
