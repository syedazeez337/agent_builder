defmodule AB.Forge.Test.FakeGitHub do
  @moduledoc """
  Loopback HTTP/1.1 fake GitHub REST server for deterministic CI tests.

  Built directly on `:gen_tcp` so tests can simulate exact HTTP responses,
  pagination headers, 403 secondary rate limits, 429 `Retry-After` responses,
  405/409 head-mismatch refusals, and dropped TCP connections mid-merge.
  """

  use GenServer

  alias AB.Data.JSON

  @recv_timeout 5_000

  @type request :: %{
          method: String.t(),
          path: String.t(),
          query: String.t() | nil,
          headers: %{optional(String.t()) => String.t()},
          raw_body: binary(),
          json: term()
        }

  @type response_spec ::
          {pos_integer(), [{String.t(), String.t()}], binary() | map() | list()}
          | :drop
          | {:drop_after_partial, binary()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec base_url(GenServer.server()) :: String.t()
  def base_url(server) do
    GenServer.call(server, :base_url, 5_000)
  end

  @spec requests(GenServer.server()) :: [request()]
  def requests(server) do
    GenServer.call(server, :requests, 5_000)
  end

  @spec set_handler(GenServer.server(), (request() -> response_spec())) :: :ok
  def set_handler(server, handler) when is_function(handler, 1) do
    GenServer.call(server, {:set_handler, handler}, 5_000)
  end

  @impl GenServer
  def init(opts) do
    handler = Keyword.get(opts, :handler, fn _req -> {404, [], %{"message" => "Not Found"}} end)

    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        packet: :raw,
        active: false,
        reuseaddr: true
      ])

    {:ok, port} = :inet.port(listen_socket)
    server = self()
    {:ok, acceptor} = Task.start_link(fn -> accept_loop(listen_socket, server) end)

    {:ok,
     %{
       listen_socket: listen_socket,
       port: port,
       acceptor: acceptor,
       handler: handler,
       requests: []
     }}
  end

  @impl GenServer
  def handle_call(:base_url, _from, state) do
    {:reply, "http://127.0.0.1:#{state.port}", state}
  end

  def handle_call(:requests, _from, state) do
    {:reply, Enum.reverse(state.requests), state}
  end

  def handle_call({:set_handler, handler}, _from, state) do
    {:reply, :ok, %{state | handler: handler}}
  end

  def handle_call({:dispatch, req}, _from, state) do
    response = state.handler.(req)
    {:reply, response, %{state | requests: [req | state.requests]}}
  end

  @impl GenServer
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen_socket)
    :ok
  end

  defp accept_loop(listen_socket, server) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        _ =
          Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
            handle_connection(socket, server)
          end)

        accept_loop(listen_socket, server)

      {:error, :closed} ->
        :ok

      {:error, _other} ->
        :ok
    end
  end

  defp handle_connection(socket, server) do
    try do
      case read_http_request(socket, "") do
        {:ok, req} ->
          response = GenServer.call(server, {:dispatch, req}, 5_000)
          send_response(socket, response)

        {:error, _reason} ->
          :ok
      end
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_http_request(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        with {:ok, method, path, query, headers} <- parse_head(head),
             {:ok, raw_body} <- read_body(socket, headers, rest) do
          json =
            case JSON.decode(raw_body) do
              {:ok, decoded} -> decoded
              {:error, _} -> nil
            end

          {:ok,
           %{
             method: method,
             path: path,
             query: query,
             headers: headers,
             raw_body: raw_body,
             json: json
           }}
        end

      [_incomplete] ->
        case :gen_tcp.recv(socket, 0, @recv_timeout) do
          {:ok, chunk} -> read_http_request(socket, buffer <> chunk)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp parse_head(head) do
    case String.split(head, "\r\n") do
      [request_line | header_lines] ->
        case String.split(request_line, " ") do
          [method, target, _version] ->
            {path, query} =
              case String.split(target, "?", parts: 2) do
                [p] -> {p, nil}
                [p, q] -> {p, q}
              end

            headers =
              Enum.reduce(header_lines, %{}, fn line, acc ->
                case String.split(line, ":", parts: 2) do
                  [k, v] -> Map.put(acc, String.downcase(String.trim(k)), String.trim(v))
                  _ -> acc
                end
              end)

            {:ok, method, path, query, headers}

          _other ->
            {:error, :malformed_request_line}
        end

      _other ->
        {:error, :empty_head}
    end
  end

  defp read_body(socket, headers, already_read) do
    content_length =
      case Map.get(headers, "content-length") do
        nil ->
          0

        raw ->
          case Integer.parse(raw) do
            {n, ""} when n >= 0 -> n
            _ -> 0
          end
      end

    read_exact(socket, already_read, content_length)
  end

  defp read_exact(_socket, buf, target) when byte_size(buf) >= target do
    {:ok, binary_part(buf, 0, target)}
  end

  defp read_exact(socket, buf, target) do
    case :gen_tcp.recv(socket, 0, @recv_timeout) do
      {:ok, chunk} -> read_exact(socket, buf <> chunk, target)
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_response(socket, :drop) do
    :inet.setopts(socket, linger: {true, 0})
    :ok
  end

  defp send_response(socket, {:drop_after_partial, bytes}) when is_binary(bytes) do
    _ = :gen_tcp.send(socket, bytes)
    :inet.setopts(socket, linger: {true, 0})
    :ok
  end

  defp send_response(socket, {status, headers, body}) when is_integer(status) do
    {encoded_body, default_ct} =
      if is_binary(body) do
        {body, "application/json"}
      else
        {JSON.encode!(body), "application/json"}
      end

    has_ct? = Enum.any?(headers, fn {k, _} -> String.downcase(k) == "content-type" end)

    all_headers =
      headers
      |> maybe_add_header(not has_ct?, "content-type", default_ct)
      |> Kernel.++([
        {"content-length", Integer.to_string(byte_size(encoded_body))},
        {"connection", "close"}
      ])

    header_lines = Enum.map_join(all_headers, "\r\n", fn {k, v} -> "#{k}: #{v}" end)
    response = "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n#{header_lines}\r\n\r\n"
    _ = :gen_tcp.send(socket, [response, encoded_body])
    :ok
  end

  defp maybe_add_header(headers, true, k, v), do: [{k, v} | headers]
  defp maybe_add_header(headers, false, _k, _v), do: headers

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(201), do: "Created"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(409), do: "Conflict"
  defp reason_phrase(422), do: "Unprocessable Entity"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(_other), do: "Status"
end
