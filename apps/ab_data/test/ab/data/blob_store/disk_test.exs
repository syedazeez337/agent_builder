defmodule AB.Data.BlobStore.DiskTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AB.Data.BlobStore
  alias AB.Data.BlobStore.Disk
  alias AB.Data.Hash

  @moduletag :tmp_dir

  defmodule MemoryStore do
    @behaviour AB.Data.BlobStore

    @impl true
    def put(agent, data) do
      bin = IO.iodata_to_binary(data)
      digest = Hash.sha256(bin)

      status =
        Agent.get_and_update(agent, fn map ->
          if Map.has_key?(map, digest) do
            {:existing, map}
          else
            {:created, Map.put(map, digest, bin)}
          end
        end)

      {:ok, %{digest: digest, size: byte_size(bin), status: status}}
    end

    @impl true
    def put_stream(agent, enum), do: put(agent, Enum.to_list(enum))

    @impl true
    def put_file(agent, path) do
      with {:ok, bytes} <- File.read(path), do: put(agent, bytes)
    end

    @impl true
    def get(agent, digest, _opts) do
      with {:ok, canonical} <- Hash.parse(digest) do
        case Agent.get(agent, &Map.fetch(&1, canonical)) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :not_found}
        end
      end
    end

    @impl true
    def reduce_verified(agent, digest, acc, fun, _opts) do
      with {:ok, bytes} <- get(agent, digest, []) do
        case fun.(bytes, acc) do
          {:cont, acc} -> {:ok, acc}
          {:halt, acc} -> {:halted, acc}
        end
      end
    end

    @impl true
    def exists?(agent, digest), do: match?({:ok, _}, stat(agent, digest))

    @impl true
    def stat(agent, digest) do
      with {:ok, bytes} <- get(agent, digest, []) do
        {:ok, canonical} = Hash.parse(digest)
        {:ok, %{digest: canonical, size: byte_size(bytes)}}
      end
    end

    @impl true
    def verify(agent, digest) do
      case get(agent, digest, []) do
        {:ok, _bytes} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def delete(agent, digest) do
      with {:ok, canonical} <- Hash.parse(digest) do
        Agent.get_and_update(agent, fn map ->
          if Map.has_key?(map, canonical) do
            {:ok, Map.delete(map, canonical)}
          else
            {{:error, :not_found}, map}
          end
        end)
      end
    end

    @impl true
    def list(agent) do
      {:ok, Agent.get(agent, fn map -> map |> Map.keys() |> Enum.sort() end)}
    end
  end

  describe "open/2" do
    test "initializes store directories with spaces and Unicode", %{tmp_dir: root} do
      store_root = Path.join(root, "blob store café 数据")
      assert {:ok, %Disk{} = store} = BlobStore.open_disk(store_root)
      assert File.dir?(store.blobs_dir)
      assert File.dir?(store.tmp_dir)
    end

    test "rejects regular file path, empty path, and invalid options", %{tmp_dir: root} do
      file_path = Path.join(root, "not_a_dir")
      File.write!(file_path, "x")

      assert {:error, :enotdir} = Disk.open(file_path)
      assert {:error, :invalid_root} = Disk.open("")
      assert {:error, {:invalid_option, :chunk_size}} = Disk.open(root, chunk_size: 0)
      assert {:error, {:invalid_option, :max_blob_bytes}} = Disk.open(root, max_blob_bytes: 0)
      assert {:error, {:invalid_option, :max_get_bytes}} = Disk.open(root, max_get_bytes: 0)
      assert {:error, {:invalid_option, :max_retries}} = Disk.open(root, max_retries: -1)
    end
  end

  describe "put/2, get/3, deduplication, and size bounds" do
    test "round-trips empty, binary, CRLF, null-byte, and large multi-chunk payloads", %{
      tmp_dir: root
    } do
      {:ok, store} = Disk.open(Path.join(root, "store"), chunk_size: 1_024)

      payloads = [
        "",
        "hello\r\nworld\n",
        <<0, 1, 2, 127, 128, 255, ?\r, ?\n, 0>>,
        :binary.copy("0123456789abcdef", 16_384)
      ]

      for payload <- payloads do
        expected_digest = Hash.sha256(payload)
        expected_size = byte_size(payload)

        assert {:ok, %{digest: ^expected_digest, size: ^expected_size, status: :created}} =
                 BlobStore.put(store, payload)

        assert BlobStore.exists?(store, expected_digest)
        assert BlobStore.exists?(store, "sha256:" <> expected_digest)
        assert {:ok, ^payload} = BlobStore.get(store, expected_digest)
        assert {:ok, ^payload} = BlobStore.get(store, "sha256:" <> expected_digest)

        assert {:ok, %{digest: ^expected_digest, size: ^expected_size}} =
                 BlobStore.stat(store, expected_digest)

        assert :ok = BlobStore.verify(store, expected_digest)
      end
    end

    test "enforces max_blob_bytes on writes and max_get_bytes on in-memory reads", %{
      tmp_dir: root
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "bounded"),
          chunk_size: 8,
          max_blob_bytes: 32,
          max_get_bytes: 16
        )

      assert {:error, {:blob_too_large, 33, 32}} =
               BlobStore.put(store, String.duplicate("x", 33))

      assert {:error, {:blob_too_large, 40, 32}} =
               BlobStore.put_stream(store, List.duplicate("12345678", 5))

      assert File.ls!(store.tmp_dir) == []

      big_src = Path.join(root, "too_big.bin")
      File.write!(big_src, String.duplicate("y", 40))
      assert {:error, {:blob_too_large, 40, 32}} = BlobStore.put_file(store, big_src)

      payload = String.duplicate("z", 24)
      assert {:ok, %{digest: digest}} = BlobStore.put(store, payload)

      assert {:error, {:blob_too_large, 24, 16}} = BlobStore.get(store, digest)
      assert {:ok, ^payload} = BlobStore.get(store, digest, max_bytes: 32)

      assert {:ok, 24} =
               BlobStore.reduce_verified(store, digest, 0, &{:cont, &2 + byte_size(&1)},
                 chunk_size: 8
               )
    end

    test "deduplicates identical binary, iodata, and JSON payloads", %{tmp_dir: root} do
      {:ok, store} = Disk.open(Path.join(root, "store"))

      assert {:ok, %{digest: d1, size: 11, status: :created}} =
               BlobStore.put(store, "hello world")

      assert {:ok, %{digest: ^d1, size: 11, status: :existing}} =
               BlobStore.put(store, ["hello", " ", "world"])

      assert {:ok, [^d1]} = BlobStore.list(store)

      json_a = %{"b" => 2, "a" => %{"y" => nil, "x" => 1}}
      json_b = %{"a" => %{"x" => 1, "y" => nil}, "b" => 2}

      assert {:ok, %{digest: jd, status: :created}} = BlobStore.put_json(store, json_a)
      assert {:ok, %{digest: ^jd, status: :existing}} = BlobStore.put_json(store, json_b)
      assert {:ok, ^json_a} = BlobStore.get_json(store, jd)
      assert {:ok, digests} = BlobStore.list(store)
      assert digests == Enum.sort([d1, jd])

      # Equal canonical numbers (10^21 and 1.0e21) share one blob address.
      assert {:ok, %{digest: nd, status: :created}} =
               BlobStore.put_json(store, %{"n" => 1_000_000_000_000_000_000_000})

      assert {:ok, %{digest: ^nd, status: :existing}} =
               BlobStore.put_json(store, %{"n" => 1.0e21})

      assert {:ok, %{"n" => decoded}} = BlobStore.get_json(store, nd)
      assert decoded == 1_000_000_000_000_000_000_000

      # 311-digit integers are rejected before writing so get_json/3 can always decode.
      assert {:error, {:encode_error, _}} =
               BlobStore.put_json(store, %{"huge" => Integer.pow(10, 310)})

      # get_json/3 enforces structural nesting depth during decode.
      deep_json = String.duplicate("[", 70) <> String.duplicate("]", 70)
      assert {:ok, %{digest: deep_digest}} = BlobStore.put(store, deep_json)
      assert {:error, {:max_depth_exceeded, 64}} = BlobStore.get_json(store, deep_digest)
    end

    test "canonical blobs keep distinct large integers distinct", %{tmp_dir: root} do
      {:ok, store} = Disk.open(Path.join(root, "store"))
      exact = 1_000_000_000_000_000_128
      neighbor = 1_000_000_000_000_000_100

      assert {:ok, %{digest: exact_digest, status: :created}} = BlobStore.put_json(store, exact)

      assert {:ok, %{digest: ^exact_digest, status: :existing}} =
               BlobStore.put_json(store, exact * 1.0)

      assert {:ok, %{digest: neighbor_digest, status: :created}} =
               BlobStore.put_json(store, neighbor)

      refute exact_digest == neighbor_digest
      assert {:ok, ^exact} = BlobStore.get_json(store, exact_digest)
      assert {:ok, ^neighbor} = BlobStore.get_json(store, neighbor_digest)
    end

    test "rejects invalid data, path traversal, and malformed digests", %{tmp_dir: root} do
      {:ok, store} = Disk.open(Path.join(root, "store"))
      assert {:error, :invalid_data} = BlobStore.put(store, :not_iodata)
      assert {:error, :invalid_data} = BlobStore.put(store, [:bad_element])

      bad_digests = [
        "../escape",
        "..\\escape",
        "C:/Windows/System32",
        "short",
        String.duplicate("A", 64),
        String.duplicate("a", 63) <> "\0",
        nil
      ]

      for bad <- bad_digests do
        assert {:error, :invalid_digest} = BlobStore.get(store, bad)
        assert {:error, :invalid_digest} = BlobStore.stat(store, bad)
        assert {:error, :invalid_digest} = BlobStore.verify(store, bad)
        assert {:error, :invalid_digest} = BlobStore.delete(store, bad)
        refute BlobStore.exists?(store, bad)
      end

      missing = Hash.sha256("never stored")
      assert {:error, :not_found} = BlobStore.get(store, missing)
      assert {:error, :not_found} = BlobStore.stat(store, missing)
      assert {:error, :not_found} = BlobStore.verify(store, missing)
      assert {:error, :not_found} = BlobStore.delete(store, missing)
    end
  end

  describe "streaming, put_file/2, verification, and cleanup" do
    test "streams writes and reads, supports reduce_verified/5, and closes handles on halt", %{
      tmp_dir: root
    } do
      {:ok, store} = Disk.open(Path.join(root, "store"), chunk_size: 16)
      chunks = for i <- 1..50, do: "chunk-#{String.pad_leading(Integer.to_string(i), 3, "0")}\n"
      expected = IO.iodata_to_binary(chunks)

      assert {:ok, %{digest: digest, size: size, status: :created}} =
               BlobStore.put_stream(store, chunks)

      assert size == byte_size(expected)

      assert {:ok, %{digest: ^digest, size: ^size, status: :existing}} =
               BlobStore.put_stream(store, chunks)

      assert {:ok, rev_chunks} =
               BlobStore.reduce_verified(
                 store,
                 digest,
                 [],
                 fn chunk, acc -> {:cont, [chunk | acc]} end,
                 chunk_size: 32
               )

      assert IO.iodata_to_binary(Enum.reverse(rev_chunks)) == expected

      assert {:halted, [first_chunk]} =
               BlobStore.reduce_verified(
                 store,
                 digest,
                 [],
                 fn chunk, acc -> {:halt, [chunk | acc]} end,
                 chunk_size: 8
               )

      assert byte_size(first_chunk) == 8

      # The early halt above released the OS file handle, so delete succeeds on Windows.
      assert :ok = BlobStore.delete(store, digest)
      refute BlobStore.exists?(store, digest)
    end

    test "ingests files with put_file/2 and rejects missing or directory sources", %{
      tmp_dir: root
    } do
      {:ok, store} = Disk.open(Path.join(root, "store"), chunk_size: 256)
      src = Path.join(root, "source.bin")
      content = :binary.copy(<<0, 42, ?\r, ?\n, 255>>, 500)
      File.write!(src, content)

      assert {:ok, %{digest: digest, size: 2_500, status: :created}} =
               BlobStore.put_file(store, src)

      assert {:ok, %{digest: ^digest, size: 2_500, status: :existing}} =
               BlobStore.put_file(store, src)

      assert {:ok, ^content} = BlobStore.get(store, digest)

      assert {:error, :enoent} = BlobStore.put_file(store, Path.join(root, "missing.bin"))
      assert {:error, :eisdir} = BlobStore.put_file(store, root)
    end

    test "refuses to acknowledge corrupt existing blobs on put, stream, file, get, and verify", %{
      tmp_dir: root
    } do
      {:ok, store} = Disk.open(Path.join(root, "store"))
      original = "original content"
      {:ok, %{digest: digest}} = BlobStore.put(store, original)
      {:ok, blob_file} = Disk.path_for(store, digest)

      File.write!(blob_file, "tampered content")
      tampered_digest = Hash.sha256("tampered content")

      log =
        capture_log(fn ->
          assert {:error, {:corrupted, ^digest, ^tampered_digest}} =
                   BlobStore.put(store, original)

          assert {:error, {:corrupted, ^digest, ^tampered_digest}} =
                   BlobStore.put_stream(store, [original])

          assert {:error, {:corrupted, ^digest, ^tampered_digest}} = BlobStore.get(store, digest)

          assert {:error, {:corrupted, ^digest, ^tampered_digest}} =
                   BlobStore.verify(store, digest)

          assert {:error, {:corrupted, ^digest, ^tampered_digest}} =
                   BlobStore.reduce_verified(store, digest, 0, fn c, n ->
                     {:cont, n + byte_size(c)}
                   end)

          src = Path.join(root, "original.bin")
          File.write!(src, original)

          assert {:error, {:corrupted, ^digest, ^tampered_digest}} =
                   BlobStore.put_file(store, src)

          assert {:ok, "tampered content"} = BlobStore.get(store, digest, verify: false)
        end)

      assert log =~ "blob integrity mismatch detected"
    end

    test "verify/2 rejects a directory placed at a blob path", %{tmp_dir: root} do
      {:ok, store} = Disk.open(Path.join(root, "store"))
      digest = Hash.sha256("dir-target")
      {:ok, target} = Disk.path_for(store, digest)
      File.mkdir_p!(target)

      assert {:error, :not_found} = BlobStore.verify(store, digest)
      assert {:error, :not_found} = BlobStore.stat(store, digest)
    end

    test "cleans up failed stream temp files and prunes orphaned tmp files", %{tmp_dir: root} do
      {:ok, store} = Disk.open(Path.join(root, "store"))

      bad_stream =
        Stream.map(1..3, fn
          1 -> "good"
          2 -> raise "boom mid-stream"
          3 -> "never"
        end)

      assert {:error, {:stream_error, "boom mid-stream"}} =
               BlobStore.put_stream(store, bad_stream)

      assert {:error, :invalid_chunk} = BlobStore.put_stream(store, ["ok", :not_a_chunk])
      assert File.ls!(store.tmp_dir) == []

      File.write!(Path.join(store.tmp_dir, "orphan-1.tmp"), "partial")
      File.write!(Path.join(store.tmp_dir, "orphan-2.tmp"), "partial")
      File.write!(Path.join(store.tmp_dir, "keep.txt"), "not tmp")

      assert {:ok, 2} = Disk.prune_tmp(store)
      assert File.ls!(store.tmp_dir) == ["keep.txt"]
    end

    test "concurrent writers putting the same payload produce exactly one :created", %{
      tmp_dir: root
    } do
      {:ok, store} = Disk.open(Path.join(root, "store"))
      payload = :binary.copy("concurrent-blob-data-", 4_000)
      expected_digest = Hash.sha256(payload)

      results =
        1..16
        |> Task.async_stream(
          fn i ->
            if rem(i, 2) == 0 do
              BlobStore.put(store, payload)
            else
              BlobStore.put_stream(store, [payload])
            end
          end,
          max_concurrency: 16,
          ordered: false
        )
        |> Enum.map(fn {:ok, res} -> res end)

      statuses =
        Enum.map(results, fn {:ok, %{digest: ^expected_digest, status: status}} -> status end)

      assert Enum.count(statuses, &(&1 == :created)) == 1
      assert Enum.count(statuses, &(&1 == :existing)) == 15
      assert {:ok, [^expected_digest]} = BlobStore.list(store)
      assert :ok = BlobStore.verify(store, expected_digest)
      assert File.ls!(store.tmp_dir) == []
    end
  end

  describe "behaviour dispatch via {module, state}" do
    test "dispatches BlobStore facade functions to custom behaviour implementations" do
      agent = start_supervised!({Agent, fn -> %{} end})
      store = {MemoryStore, agent}

      assert {:ok, %{digest: digest, status: :created}} =
               BlobStore.put_json(store, %{"ok" => true})

      assert {:ok, %{digest: ^digest, status: :existing}} =
               BlobStore.put_json(store, %{"ok" => true})

      assert {:ok, %{"ok" => true}} = BlobStore.get_json(store, digest)

      assert {:ok, bytes} =
               BlobStore.reduce_verified(store, digest, [], fn chunk, acc ->
                 {:cont, [chunk | acc]}
               end)

      assert IO.iodata_to_binary(bytes) == ~s({"ok":true})
      assert BlobStore.exists?(store, digest)
      assert {:ok, [^digest]} = BlobStore.list(store)
      assert :ok = BlobStore.delete(store, digest)
      refute BlobStore.exists?(store, digest)
    end
  end
end
