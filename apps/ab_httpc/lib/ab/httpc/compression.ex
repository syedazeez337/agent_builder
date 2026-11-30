defmodule AB.HTTPC.Compression do
  @moduledoc false

  @spec content_encoding(map() | list()) ::
          :identity | :gzip | :deflate | {:unsupported, String.t()}
  def content_encoding(headers) do
    tokens =
      headers
      |> find_all_headers("content-encoding")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))

    non_identity = Enum.reject(tokens, &(&1 == "identity"))

    case non_identity do
      [] -> :identity
      ["gzip"] -> :gzip
      ["x-gzip"] -> :gzip
      ["deflate"] -> :deflate
      other -> {:unsupported, Enum.join(other, ", ")}
    end
  end

  @spec decompress_bounded(binary(), :identity | :gzip | :deflate, pos_integer()) ::
          {:ok, binary()}
          | {:error,
             {:response_too_large, pos_integer(), pos_integer()} | :invalid_compressed_body}
  def decompress_bounded(body, :identity, max_bytes)
      when is_binary(body) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(body) > max_bytes do
      {:error, {:response_too_large, byte_size(body), max_bytes}}
    else
      {:ok, body}
    end
  end

  def decompress_bounded(<<>>, _encoding, _max_bytes), do: {:ok, <<>>}

  def decompress_bounded(body, encoding, max_bytes)
      when is_binary(body) and encoding in [:gzip, :deflate] and is_integer(max_bytes) and
             max_bytes > 0 do
    z = open_inflater(encoding)

    try do
      case safe_inflate_bounded(z, body, max_bytes, 0, []) do
        {:ok, chunks, _total} ->
          :ok = :zlib.inflateEnd(z)
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      ErlangError -> {:error, :invalid_compressed_body}
    after
      safe_close(z)
    end
  end

  @spec init_stream(:identity | :gzip | :deflate) :: {:ok, :identity | :zlib.zstream()}
  def init_stream(:identity), do: {:ok, :identity}

  def init_stream(encoding) when encoding in [:gzip, :deflate] do
    {:ok, open_inflater(encoding)}
  end

  @spec feed_stream(:identity | :zlib.zstream(), binary(), pos_integer()) ::
          {:ok, binary()}
          | {:error,
             {:response_too_large, pos_integer(), pos_integer()} | :invalid_compressed_body}
  def feed_stream(:identity, chunk, _max_bytes), do: {:ok, chunk}
  def feed_stream(_z, <<>>, _max_bytes), do: {:ok, <<>>}

  def feed_stream(z, chunk, max_bytes) do
    case safe_inflate_bounded(z, chunk, max_bytes, 0, []) do
      {:ok, chunks, _total} ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    ErlangError -> {:error, :invalid_compressed_body}
  end

  @spec finish_stream(:identity | :zlib.zstream()) :: :ok | {:error, :invalid_compressed_body}
  def finish_stream(:identity), do: :ok

  def finish_stream(z) do
    try do
      _ = :zlib.inflateEnd(z)
      :ok
    rescue
      ErlangError -> {:error, :invalid_compressed_body}
    after
      safe_close(z)
    end
  end

  @spec close_stream(:identity | :zlib.zstream() | nil) :: :ok
  def close_stream(nil), do: :ok
  def close_stream(:identity), do: :ok
  def close_stream(z), do: safe_close(z)

  defp open_inflater(:gzip) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, 31, :reset)
    z
  end

  defp open_inflater(:deflate) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, 15)
    z
  end

  defp safe_inflate_bounded(z, input, max_bytes, total, acc) do
    case :zlib.safeInflate(z, input) do
      {:continue, out} ->
        out_bin = IO.iodata_to_binary(out)
        next_total = total + byte_size(out_bin)

        if next_total > max_bytes do
          {:error, {:response_too_large, next_total, max_bytes}}
        else
          safe_inflate_bounded(z, [], max_bytes, next_total, [out_bin | acc])
        end

      {:finished, out} ->
        out_bin = IO.iodata_to_binary(out)
        next_total = total + byte_size(out_bin)

        if next_total > max_bytes do
          {:error, {:response_too_large, next_total, max_bytes}}
        else
          {:ok, [out_bin | acc], next_total}
        end
    end
  end

  defp safe_close(z) do
    :zlib.close(z)
    :ok
  rescue
    _ -> :ok
  end

  defp find_all_headers(headers, target) when is_map(headers) do
    Enum.flat_map(headers, fn {name, val} ->
      if String.downcase(to_string(name)) == target do
        case val do
          list when is_list(list) -> Enum.filter(list, &is_binary/1)
          bin when is_binary(bin) -> [bin]
          _ -> []
        end
      else
        []
      end
    end)
  end

  defp find_all_headers(headers, target) when is_list(headers) do
    Enum.flat_map(headers, fn
      {name, val} when is_binary(val) ->
        if String.downcase(to_string(name)) == target, do: [val], else: []

      _ ->
        []
    end)
  end

  defp find_all_headers(_, _), do: []
end
