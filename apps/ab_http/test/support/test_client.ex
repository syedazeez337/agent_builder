defmodule AB.HTTP.TestClient do
  @moduledoc false

  @default_timeout 5_000

  @spec request(:inet.ip_address(), 1..65_535, keyword()) :: {:ok, map()} | {:error, term()}
  def request(ip, port, opts \\ []) do
    method = Keyword.get(opts, :method, "GET")
    path = Keyword.get(opts, :path, "/ok")
    version = Keyword.get(opts, :version, "HTTP/1.1")
    extra_headers = Keyword.get(opts, :headers, [])

    host_headers =
      case Keyword.fetch(opts, :host) do
        {:ok, nil} -> []
        {:ok, host} -> [{"Host", host}]
        :error -> []
      end

    auth_headers =
      case Keyword.fetch(opts, :token) do
        {:ok, nil} -> []
        {:ok, token} -> [{"Authorization", "Bearer " <> token}]
        :error -> []
      end

    all_headers = host_headers ++ auth_headers ++ extra_headers ++ [{"Connection", "close"}]
    header_lines = Enum.map(all_headers, fn {name, value} -> "#{name}: #{value}\r\n" end)
    raw = IO.iodata_to_binary(["#{method} #{path} #{version}\r\n", header_lines, "\r\n"])

    raw_request(ip, port, raw, Keyword.take(opts, [:timeout]))
  end

  @spec raw_request(:inet.ip_address(), 1..65_535, iodata(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def raw_request(ip, port, payload, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    family = if tuple_size(ip) == 8, do: :inet6, else: :inet

    with {:ok, sock} <- :gen_tcp.connect(ip, port, [:binary, family, active: false], timeout) do
      try do
        send_result = :gen_tcp.send(sock, payload)

        case {send_result, recv_all(sock, timeout, [])} do
          {_, {:ok, ""}} -> {:error, :closed_without_response}
          {_, {:ok, raw}} -> parse_response(raw)
          {{:error, reason}, {:error, _}} -> {:error, reason}
          {:ok, {:error, reason}} -> {:error, reason}
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  @spec header(map(), String.t()) :: String.t() | nil
  def header(%{headers: headers}, name) do
    target = String.downcase(name, :ascii)

    case Enum.find(headers, fn {k, _v} -> k == target end) do
      {_, value} -> value
      nil -> nil
    end
  end

  defp recv_all(socket, timeout, acc) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, chunk} ->
        recv_all(socket, timeout, [chunk | acc])

      {:error, :closed} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      # On Windows Winsock, a server closing immediately after sending a 4xx
      # error response with unread request bytes can report :econnreset.
      {:error, :econnreset} when acc != [] ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_response(raw) do
    case String.split(raw, "\r\n\r\n", parts: 2) do
      [head, body] ->
        [status_line | header_lines] = String.split(head, "\r\n")

        with {:ok, status} <- parse_status(status_line) do
          headers =
            Enum.flat_map(header_lines, fn line ->
              case String.split(line, ":", parts: 2) do
                [name, value] -> [{String.downcase(name, :ascii), String.trim(value)}]
                _ -> []
              end
            end)

          {:ok, %{status: status, headers: headers, body: body, raw: raw}}
        end

      _ ->
        {:error, {:malformed_response, raw}}
    end
  end

  defp parse_status(line) do
    case String.split(line, " ", parts: 3) do
      ["HTTP/" <> _, code_str | _] ->
        case Integer.parse(code_str) do
          {status, ""} -> {:ok, status}
          _ -> {:error, {:malformed_status_line, line}}
        end

      _ ->
        {:error, {:malformed_status_line, line}}
    end
  end
end
