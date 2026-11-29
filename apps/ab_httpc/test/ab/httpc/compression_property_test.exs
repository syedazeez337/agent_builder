defmodule AB.HTTPC.CompressionPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTPC.Compression

  property "decompress_bounded enforces max_bytes for identity bodies" do
    check all(
            body <- binary(max_length: 256),
            max_bytes <- integer(1..128)
          ) do
      if byte_size(body) > max_bytes do
        expected_size = byte_size(body)

        assert {:error, {:response_too_large, ^expected_size, ^max_bytes}} =
                 Compression.decompress_bounded(body, :identity, max_bytes)
      else
        assert {:ok, ^body} = Compression.decompress_bounded(body, :identity, max_bytes)
      end
    end
  end

  property "content_encoding rejects stacked or unsupported content-encoding headers" do
    check all(
            first <- member_of(["gzip", "deflate", "x-gzip"]),
            second <- member_of(["br", "zstd", "gzip", "deflate"])
          ) do
      list_headers = [{"content-encoding", first}, {"content-encoding", second}]
      assert {:unsupported, _} = Compression.content_encoding(list_headers)

      combined_headers = [{"content-encoding", "#{first}, #{second}"}]
      assert {:unsupported, _} = Compression.content_encoding(combined_headers)

      map_headers = %{"content-encoding" => [first, second]}
      assert {:unsupported, _} = Compression.content_encoding(map_headers)
    end
  end

  property "gzip round-trip obeys max_bytes" do
    check all(
            payload <- binary(min_length: 1, max_length: 512),
            max_bytes <- integer(1..256)
          ) do
      compressed = :zlib.gzip(payload)

      if byte_size(payload) > max_bytes do
        assert {:error, {:response_too_large, _, ^max_bytes}} =
                 Compression.decompress_bounded(compressed, :gzip, max_bytes)
      else
        assert {:ok, ^payload} = Compression.decompress_bounded(compressed, :gzip, max_bytes)
      end
    end
  end
end
