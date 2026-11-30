defmodule AB.Data.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.BlobStore
  alias AB.Data.BlobStore.Disk
  alias AB.Data.Field
  alias AB.Data.Hash
  alias AB.Data.ID
  alias AB.Data.JSON
  alias AB.Data.Schema
  alias AB.Data.Schema.Error

  @moduletag :tmp_dir

  defp json_value_gen do
    leaf =
      one_of([
        constant(nil),
        boolean(),
        integer(),
        float(min: -1.0e9, max: 1.0e9),
        string(:utf8, max_length: 20)
      ])

    tree(leaf, fn inner ->
      one_of([
        list_of(inner, max_length: 4),
        map_of(string(:utf8, max_length: 10), inner, max_length: 4)
      ])
    end)
  end

  defp valid_prefix_gen do
    bind(integer(?a..?z), fn first ->
      bind(string([?a..?z, ?0..?9], max_length: 8), fn tail ->
        constant(<<first>> <> tail)
      end)
    end)
  end

  property "JSON encode and decode round-trip arbitrary JSON values" do
    check all(value <- json_value_gen()) do
      assert {:ok, encoded} = JSON.encode(value)
      assert {:ok, decoded} = JSON.decode(encoded)
      assert decoded == value
    end
  end

  property "canonical JSON is invariant to map key insertion order" do
    pairs_gen = list_of({string(:utf8, max_length: 8), json_value_gen()}, max_length: 8)

    check all(pairs <- pairs_gen) do
      unique_pairs = Enum.uniq_by(pairs, &elem(&1, 0))
      map_a = Map.new(unique_pairs)
      map_b = Map.new(Enum.reverse(unique_pairs))

      assert {:ok, canon_a} = JSON.encode_canonical(map_a)
      assert {:ok, canon_b} = JSON.encode_canonical(map_b)
      assert canon_a == canon_b
      assert {:ok, decoded} = JSON.decode(canon_a)
      assert decoded == map_a
    end
  end

  property "canonical JSON encodes equal integer and float values identically" do
    exp_gen = integer(0..22)

    check all(n <- integer(-1_000_000..1_000_000), exp <- exp_gen) do
      scaled = n * Integer.pow(10, exp)
      float_val = scaled * 1.0

      if scaled == float_val do
        assert {:ok, int_json} = JSON.encode_canonical(scaled)
        assert {:ok, float_json} = JSON.encode_canonical(float_val)
        assert int_json == float_json
        assert {:ok, decoded} = JSON.decode(int_json)
        assert decoded == scaled
      end
    end
  end

  property "JSON.decode/2 enforces max_depth strictly on nested arrays" do
    check all(limit <- integer(1..16), extra <- integer(1..8)) do
      depth = limit + extra
      payload = String.duplicate("[", depth) <> String.duplicate("]", depth)
      assert {:error, {:max_depth_exceeded, ^limit}} = JSON.decode(payload, max_depth: limit)

      within = String.duplicate("[", limit) <> String.duplicate("]", limit)
      assert {:ok, _decoded} = JSON.decode(within, max_depth: limit)
    end
  end

  property "JSON.decode/2 enforces max_bytes strictly on arbitrary binaries" do
    bin_gen = binary(min_length: 2, max_length: 64)

    check all(bin <- bin_gen, limit <- integer(1..(byte_size(bin) - 1))) do
      assert {:error, {:payload_too_large, size, ^limit}} = JSON.decode(bin, max_bytes: limit)
      assert size == byte_size(bin)
    end
  end

  property "Field.fetch/2 partitions every key into missing, null, or non-null value" do
    key_gen = string(:utf8, max_length: 6)
    map_gen = map_of(key_gen, one_of([constant(nil), integer()]), max_length: 6)

    check all(map <- map_gen, key <- key_gen) do
      preds = [Field.missing?(map, key), Field.null?(map, key), Field.has_value?(map, key)]
      assert Enum.count(preds, & &1) == 1

      state = Field.fetch(map, key)
      assert Field.put(map, key, state) == map
    end
  end

  property "Field.merge_patch/2 deletes keys set to nil and preserves omitted keys" do
    key_gen = string(:ascii, min_length: 1, max_length: 4)
    target_gen = map_of(key_gen, integer(), max_length: 6)
    delete_gen = list_of(key_gen, max_length: 4)
    set_gen = map_of(key_gen, integer(), max_length: 4)

    check all(target <- target_gen, delete_keys <- delete_gen, set_pairs <- set_gen) do
      patch =
        Enum.reduce(delete_keys, set_pairs, fn k, acc ->
          Map.put_new(acc, k, nil)
        end)

      merged = Field.merge_patch(target, patch)

      for {k, v} <- patch do
        if is_nil(v) do
          refute Map.has_key?(merged, k)
        else
          assert merged[k] == v
        end
      end

      for {k, v} <- target, not Map.has_key?(patch, k) do
        assert merged[k] == v
      end
    end
  end

  property "ID stays monotonic across arbitrary timestamps and clock rollbacks" do
    prefix_gen = one_of([constant(nil), valid_prefix_gen()])
    ts_gen = list_of(integer(0..2_000_000_000_000), min_length: 2, max_length: 40)

    check all(prefix <- prefix_gen, timestamps <- ts_gen) do
      gen = ID.new_generator()

      ids =
        Enum.map(timestamps, fn ts ->
          ID.new!(generator: gen, prefix: prefix, timestamp_ms: ts)
        end)

      assert ids == Enum.sort(ids)
      assert length(Enum.uniq(ids)) == length(ids)

      for id <- ids do
        assert ID.valid?(id, prefix)
        assert {:ok, %{version: 7, variant: :rfc9562, prefix: ^prefix}} = ID.parse(id)
      end
    end
  end

  property "Hash streaming matches flat SHA-256 and detects single-byte tampering" do
    check all(chunks <- list_of(binary(max_length: 64), max_length: 12)) do
      flat = IO.iodata_to_binary(chunks)
      digest = Hash.sha256(flat)

      assert Hash.valid?(digest)
      assert Hash.sha256(chunks) == digest
      assert Hash.sha256_stream(chunks) == digest
      assert {:ok, tagged} = Hash.format(digest)
      assert {:ok, ^digest} = Hash.parse(tagged)
      assert :ok = Hash.verify(flat, digest)

      if byte_size(flat) > 0 do
        <<first, rest::binary>> = flat
        tampered = <<Bitwise.bxor(first, 1), rest::binary>>
        assert {:error, :mismatch} = Hash.verify(tampered, digest)
      end
    end
  end

  property "BlobStore.Disk round-trips arbitrary binary payloads", %{tmp_dir: root} do
    {:ok, store} = Disk.open(Path.join(root, "prop_store"), chunk_size: 32)
    chunks_gen = list_of(binary(max_length: 64), max_length: 8)

    check all(chunks <- chunks_gen, max_runs: 25) do
      payload = IO.iodata_to_binary(chunks)
      expected_digest = Hash.sha256(payload)
      expected_size = byte_size(payload)

      assert {:ok, %{digest: ^expected_digest, size: ^expected_size, status: first_status}} =
               BlobStore.put(store, payload)

      assert first_status in [:created, :existing]

      assert {:ok, %{digest: ^expected_digest, size: ^expected_size, status: :existing}} =
               BlobStore.put_stream(store, chunks)

      assert {:ok, ^payload} = BlobStore.get(store, expected_digest)
      assert :ok = BlobStore.verify(store, expected_digest)
    end
  end

  property "Schema validates tool arguments and emits JSON-safe errors" do
    compiled =
      Schema.compile!(%{
        "type" => "object",
        "required" => ["path"],
        "additionalProperties" => false,
        "properties" => %{
          "path" => %{"type" => "string", "minLength" => 1},
          "limit" => %{"type" => ["integer", "null"], "minimum" => 1}
        }
      })

    path_gen = string(:utf8, min_length: 1, max_length: 24)
    limit_gen = one_of([constant(nil), integer(1..1000)])

    check all(path <- path_gen, limit <- limit_gen, include_limit? <- boolean()) do
      valid_obj =
        if include_limit?, do: %{"path" => path, "limit" => limit}, else: %{"path" => path}

      assert :ok = Schema.validate(compiled, valid_obj)

      bad_obj = Map.put(valid_obj, "path", 123)
      assert {:error, [%Error{} | _] = errors} = Schema.validate(compiled, bad_obj)
      assert {:ok, _encoded} = JSON.encode(errors)
    end
  end

  property "JSON.decode rejects integers over 310 digits and accepts up to 310 digits" do
    check all(
            digits <- integer(1..500),
            negative? <- boolean(),
            lead <- integer(1..9)
          ) do
      sign = if negative?, do: "-", else: ""
      literal = sign <> Integer.to_string(lead) <> String.duplicate("9", digits - 1)

      if digits > 310 do
        assert {:error, {:integer_too_large, ^digits}} = JSON.decode(literal)
      else
        assert {:ok, value} = JSON.decode(literal)
        assert :ok = JSON.validate_value(value)
        assert {:ok, _encoded} = JSON.encode(value)
      end
    end
  end

  property "JSON.decode enforces max_nodes across flat arrays" do
    check all(
            max_nodes <- integer(2..20),
            count <- integer(1..30)
          ) do
      payload = "[" <> Enum.map_join(1..count, ",", &Integer.to_string/1) <> "]"
      # 1 node for array + count leaf nodes
      if count + 1 > max_nodes do
        assert {:error, {:max_nodes_exceeded, ^max_nodes}} =
                 JSON.decode(payload, max_nodes: max_nodes)
      else
        assert {:ok, list} = JSON.decode(payload, max_nodes: max_nodes)
        assert length(list) == count
      end
    end
  end

  property "JSON boundary functions return error tuples for non-keyword option lists" do
    check all(bad_opts <- list_of(one_of([integer(), binary()]), min_length: 1, max_length: 4)) do
      assert {:error, {:invalid_option, :opts}} = JSON.decode("1", bad_opts)
      assert {:error, {:encode_error, _}} = JSON.encode(1, bad_opts)
      assert {:error, {:invalid_option, :opts}} = JSON.validate_value(1, bad_opts)
    end
  end
end
