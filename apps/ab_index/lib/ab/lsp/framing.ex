defmodule AB.LSP.Framing do
  @moduledoc """
  Streaming JSON-RPC `Content-Length` framing for Language Server Protocol (Rung 26).

  Enforces a strict maximum frame size (`max_frame_bytes`, default 8 MiB) so
  hostile or corrupt language servers cannot exhaust node memory (W9).
  """

  @default_max_frame_bytes 8 * 1024 * 1024

  @doc "Encodes a JSON-RPC message map into a `Content-Length` framed binary."
  @spec encode(map()) :: {:ok, binary()} | {:error, term()}
  def encode(message) when is_map(message) do
    body = JSON.encode!(message)
    {:ok, "Content-Length: #{byte_size(body)}\r\n\r\n" <> body}
  rescue
    e -> {:error, {:encode_failed, Exception.message(e)}}
  end

  @doc """
  Decodes zero or more complete JSON-RPC messages from `buffer`.
  Returns `{:ok, [message], remainder}` or `{:error, reason}`.
  """
  @spec decode(binary(), keyword()) :: {:ok, [map()], binary()} | {:error, term()}
  def decode(buffer, opts \\ []) when is_binary(buffer) do
    max_bytes = Keyword.get(opts, :max_frame_bytes, @default_max_frame_bytes)
    do_decode(buffer, max_bytes, [])
  end

  defp do_decode(buffer, max_bytes, acc) do
    case :binary.match(buffer, "\r\n\r\n") do
      :nomatch ->
        if byte_size(buffer) > 16_384 do
          {:error, :header_too_large}
        else
          {:ok, Enum.reverse(acc), buffer}
        end

      {header_end, 4} ->
        headers_bin = binary_part(buffer, 0, header_end)
        rest = binary_part(buffer, header_end + 4, byte_size(buffer) - header_end - 4)

        with {:ok, content_len} <- parse_content_length(headers_bin, max_bytes) do
          if byte_size(rest) < content_len do
            {:ok, Enum.reverse(acc), buffer}
          else
            body = binary_part(rest, 0, content_len)
            tail = binary_part(rest, content_len, byte_size(rest) - content_len)

            case JSON.decode(body) do
              {:ok, msg} when is_map(msg) ->
                do_decode(tail, max_bytes, [msg | acc])

              {:ok, _other} ->
                {:error, :invalid_json_rpc_payload}

              {:error, reason} ->
                {:error, {:invalid_json, reason}}
            end
          end
        end
    end
  end

  defp parse_content_length(headers_bin, max_bytes) do
    headers_bin
    |> String.split("\r\n", trim: true)
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            String.trim(v)
          else
            nil
          end

        _ ->
          nil
      end
    end)
    |> case do
      nil ->
        {:error, :missing_content_length}

      val ->
        case Integer.parse(val) do
          {len, ""} when len >= 0 and len <= max_bytes -> {:ok, len}
          {len, ""} when len > max_bytes -> {:error, :frame_too_large}
          _ -> {:error, :invalid_content_length}
        end
    end
  end
end
