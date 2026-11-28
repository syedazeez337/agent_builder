defmodule AB.HTTPC.TestServer do
  @moduledoc false

  use GenServer

  alias AB.Observe.Label

  @call_timeout 5_000
  @io_timeout 5_000
  @handshake_timeout 5_000

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: {__MODULE__, make_ref()},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 5_000,
      type: :worker
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec info(pid()) :: %{
          port: pos_integer(),
          url: String.t(),
          host_key: String.t(),
          scheme: :http | :https
        }
  def info(server) when is_pid(server) do
    GenServer.call(server, :info, @call_timeout)
  end

  @spec request_count(pid()) :: non_neg_integer()
  def request_count(server) when is_pid(server) do
    GenServer.call(server, :request_count, @call_timeout)
  end

  @spec set_handler(pid(), (map() -> term())) :: :ok
  def set_handler(server, handler) when is_pid(server) and is_function(handler, 1) do
    GenServer.call(server, {:set_handler, handler}, @call_timeout)
  end

  @impl GenServer
  def init(opts) do
    Label.set(:httpc_test_server)
    scheme = Keyword.get(opts, :scheme, :http)
    ssl_opts = Keyword.get(opts, :ssl_opts, [])
    handler = Keyword.fetch!(opts, :handler)

    counter = :atomics.new(1, signed: false)
    table = :ets.new(:ab_httpc_test_server, [:set, :protected, read_concurrency: true])
    :ets.insert(table, {:handler, handler})

    with {:ok, listen_socket, port} <- open_listener(scheme, ssl_opts) do
      ctx = %{
        scheme: scheme,
        listen_socket: listen_socket,
        counter: counter,
        table: table
      }

      {:ok, acceptor_pid} =
        Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
          Label.set(:httpc_test_acceptor)
          accept_loop(ctx)
        end)

      state = %{
        scheme: scheme,
        port: port,
        listen_socket: listen_socket,
        counter: counter,
        table: table,
        acceptor_pid: acceptor_pid
      }

      {:ok, state}
    end
  end

  @impl GenServer
  def handle_call(:info, _from, state) do
    scheme_str = Atom.to_string(state.scheme)

    info = %{
      port: state.port,
      url: "#{scheme_str}://127.0.0.1:#{state.port}",
      host_key: "127.0.0.1:#{state.port}",
      scheme: state.scheme
    }

    {:reply, info, state}
  end

  def handle_call(:request_count, _from, state) do
    {:reply, :atomics.get(state.counter, 1), state}
  end

  def handle_call({:set_handler, handler}, _from, state) do
    :ets.insert(state.table, {:handler, handler})
    {:reply, :ok, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    close_socket(state.scheme, state.listen_socket)
    :ok
  end

  defp open_listener(:http, _ssl_opts) do
    opts = [
      :binary,
      {:ip, {127, 0, 0, 1}},
      {:packet, :raw},
      {:active, false},
      {:reuseaddr, true},
      {:nodelay, true},
      {:backlog, 128}
    ]

    with {:ok, sock} <- :gen_tcp.listen(0, opts),
         {:ok, {_ip, port}} <- :inet.sockname(sock) do
      {:ok, sock, port}
    end
  end

  defp open_listener(:https, ssl_opts) do
    opts =
      [
        :binary,
        {:ip, {127, 0, 0, 1}},
        {:packet, :raw},
        {:active, false},
        {:reuseaddr, true},
        {:nodelay, true},
        {:backlog, 128}
      ] ++ ssl_opts

    with {:ok, sock} <- :ssl.listen(0, opts),
         {:ok, {_ip, port}} <- :ssl.sockname(sock) do
      {:ok, sock, port}
    end
  end

  defp accept_loop(ctx) do
    case accept_socket(ctx.scheme, ctx.listen_socket) do
      {:ok, client_socket} ->
        {:ok, worker_pid} =
          Task.Supervisor.start_child(AB.Observe.TaskSupervisor, fn ->
            Label.set(:httpc_test_conn)
            serve_connection(ctx, client_socket)
          end)

        hand_off_socket(ctx.scheme, client_socket, worker_pid)
        send(worker_pid, :socket_ready)
        accept_loop(ctx)

      {:error, :closed} ->
        :ok

      {:error, :einval} ->
        :ok

      {:error, _other} ->
        accept_loop(ctx)
    end
  end

  defp accept_socket(:http, listen_socket), do: :gen_tcp.accept(listen_socket)
  defp accept_socket(:https, listen_socket), do: :ssl.transport_accept(listen_socket)

  defp hand_off_socket(:http, socket, pid), do: :gen_tcp.controlling_process(socket, pid)
  defp hand_off_socket(:https, socket, pid), do: :ssl.controlling_process(socket, pid)

  defp serve_connection(ctx, socket) do
    receive do
      :socket_ready -> :ok
    after
      @io_timeout -> :ok
    end

    try do
      with {:ok, active_socket} <- maybe_handshake(ctx.scheme, socket) do
        conn_id = System.unique_integer([:positive])
        serve_loop(ctx, active_socket, conn_id)
        close_socket(ctx.scheme, active_socket)
      else
        _ ->
          close_socket(ctx.scheme, socket)
      end
    rescue
      _ -> close_socket(ctx.scheme, socket)
    catch
      _, _ -> close_socket(ctx.scheme, socket)
    end
  end

  defp serve_loop(ctx, active_socket, conn_id) do
    case read_request(ctx.scheme, active_socket) do
      {:ok, req} ->
        count = :atomics.add_get(ctx.counter, 1, 1)
        req = req |> Map.put(:count, count) |> Map.put(:conn_id, conn_id)
        handler = fetch_handler(ctx.table)

        if handler do
          case execute_action(ctx.scheme, active_socket, handler.(req)) do
            :keep_alive -> serve_loop(ctx, active_socket, conn_id)
            :close -> :ok
          end
        else
          :ok
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp fetch_handler(table) do
    case :ets.lookup(table, :handler) do
      [{:handler, handler}] -> handler
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp maybe_handshake(:http, socket), do: {:ok, socket}
  defp maybe_handshake(:https, socket), do: :ssl.handshake(socket, @handshake_timeout)

  defp read_request(scheme, socket) do
    with {:ok, header_block, rest} <- read_until_headers_end(scheme, socket, ""),
         {:ok, method, path, headers} <- parse_request_head(header_block),
         {:ok, body} <- read_body(scheme, socket, headers, rest) do
      {:ok, %{method: method, path: path, headers: headers, body: body}}
    end
  end

  defp read_until_headers_end(scheme, socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_incomplete] ->
        case recv_bytes(scheme, socket, 0) do
          {:ok, chunk} -> read_until_headers_end(scheme, socket, buffer <> chunk)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp parse_request_head(header_block) do
    case String.split(header_block, "\r\n") do
      [request_line | header_lines] ->
        case String.split(request_line, " ", parts: 3) do
          [method, path, _version] ->
            headers = parse_headers(header_lines)
            {:ok, method, path, headers}

          _ ->
            {:error, :malformed_request_line}
        end

      _ ->
        {:error, :empty_request}
    end
  end

  defp parse_headers(lines) do
    Enum.reduce(lines, %{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          Map.put(acc, String.downcase(String.trim(name)), String.trim(value))

        _ ->
          acc
      end
    end)
  end

  defp read_body(scheme, socket, headers, initial) do
    content_length =
      case Map.get(headers, "content-length") do
        nil -> 0
        raw -> String.to_integer(raw)
      end

    read_exact(scheme, socket, initial, content_length)
  end

  defp read_exact(_scheme, _socket, buf, target) when byte_size(buf) >= target do
    {:ok, binary_part(buf, 0, target)}
  end

  defp read_exact(scheme, socket, buf, target) do
    case recv_bytes(scheme, socket, 0) do
      {:ok, chunk} -> read_exact(scheme, socket, buf <> chunk, target)
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute_action(_scheme, _socket, :close_immediately), do: :close

  defp execute_action(scheme, socket, {:raw, iodata}) do
    _ = send_bytes(scheme, socket, iodata)
    :close
  end

  defp execute_action(scheme, socket, {:response, status, headers, body}) do
    body_bin = IO.iodata_to_binary(body)

    header_lines =
      headers
      |> put_default_header("content-length", Integer.to_string(byte_size(body_bin)))
      |> put_default_header("connection", "close")
      |> format_headers()

    payload = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      header_lines,
      "\r\n",
      body_bin
    ]

    _ = send_bytes(scheme, socket, payload)
    :close
  end

  defp execute_action(scheme, socket, {:keep_alive, status, headers, body}) do
    case send_keep_alive_response(scheme, socket, status, headers, body) do
      :ok -> :keep_alive
      {:error, _} -> :close
    end
  end

  defp execute_action(
         scheme,
         socket,
         {:keep_alive_then_drop, status, headers, body, notify_pid, tag}
       ) do
    case send_keep_alive_response(scheme, socket, status, headers, body) do
      :ok ->
        mon = Process.monitor(notify_pid)
        send(notify_pid, {:server_keep_alive_idle, tag, self()})

        receive do
          {:drop_idle, ^tag} -> :ok
          {:DOWN, ^mon, :process, ^notify_pid, _reason} -> :ok
        after
          @io_timeout -> :ok
        end

        Process.demonitor(mon, [:flush])
        close_socket(scheme, socket)
        send(notify_pid, {:idle_dropped, tag})
        :close

      {:error, _} ->
        :close
    end
  end

  defp execute_action(scheme, socket, {:stream, status, headers, actions}) do
    header_lines =
      headers
      |> put_default_header("transfer-encoding", "chunked")
      |> put_default_header("connection", "close")
      |> format_headers()

    head = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      header_lines,
      "\r\n"
    ]

    with :ok <- send_bytes(scheme, socket, head) do
      run_stream_actions(scheme, socket, actions)
    end

    :close
  end

  defp send_keep_alive_response(scheme, socket, status, headers, body) do
    body_bin = IO.iodata_to_binary(body)

    header_lines =
      headers
      |> put_default_header("content-length", Integer.to_string(byte_size(body_bin)))
      |> put_default_header("connection", "keep-alive")
      |> format_headers()

    payload = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\n",
      header_lines,
      "\r\n",
      body_bin
    ]

    send_bytes(scheme, socket, payload)
  end

  defp run_stream_actions(scheme, socket, []) do
    _ = send_bytes(scheme, socket, "0\r\n\r\n")
    :ok
  end

  defp run_stream_actions(_scheme, _socket, [:drop | _rest]) do
    :ok
  end

  defp run_stream_actions(scheme, socket, [:done | _rest]) do
    _ = send_bytes(scheme, socket, "0\r\n\r\n")
    :ok
  end

  defp run_stream_actions(scheme, socket, [{:chunk, <<>>} | rest]) do
    run_stream_actions(scheme, socket, rest)
  end

  defp run_stream_actions(scheme, socket, [{:chunk, data} | rest]) when is_binary(data) do
    frame = [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"]

    case send_bytes(scheme, socket, frame) do
      :ok -> run_stream_actions(scheme, socket, rest)
      {:error, _} -> :ok
    end
  end

  defp run_stream_actions(scheme, socket, [{:await, pid, tag} | rest]) do
    mon = Process.monitor(pid)
    send(pid, {:server_ready, tag, self()})

    result =
      receive do
        {:continue, ^tag} -> :continue
        {:drop, ^tag} -> :drop
        {:DOWN, ^mon, :process, ^pid, _reason} -> :drop
      after
        @io_timeout -> :drop
      end

    Process.demonitor(mon, [:flush])

    case result do
      :continue -> run_stream_actions(scheme, socket, rest)
      :drop -> :ok
    end
  end

  defp run_stream_actions(scheme, socket, [{:notify, pid, msg} | rest]) do
    send(pid, msg)
    run_stream_actions(scheme, socket, rest)
  end

  defp run_stream_actions(scheme, socket, [{:await_client_close, pid, tag} | _rest]) do
    send(pid, {:server_waiting_close, tag})

    case recv_bytes(scheme, socket, 0) do
      {:error, :closed} -> send(pid, {:peer_closed, tag})
      {:error, reason} -> send(pid, {:peer_closed_error, tag, reason})
      {:ok, _} -> send(pid, {:peer_sent_data, tag})
    end

    :ok
  end

  defp run_stream_actions(scheme, socket, [{:raw_bytes, data} | rest]) do
    case send_bytes(scheme, socket, data) do
      :ok -> run_stream_actions(scheme, socket, rest)
      {:error, _} -> :ok
    end
  end

  defp put_default_header(headers, name, value) do
    lower = String.downcase(name)

    if Enum.any?(headers, fn {k, _v} -> String.downcase(k) == lower end) do
      headers
    else
      headers ++ [{name, value}]
    end
  end

  defp format_headers(headers) do
    Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end)
  end

  defp recv_bytes(:http, socket, length), do: :gen_tcp.recv(socket, length, @io_timeout)
  defp recv_bytes(:https, socket, length), do: :ssl.recv(socket, length, @io_timeout)

  defp send_bytes(:http, socket, data), do: :gen_tcp.send(socket, data)
  defp send_bytes(:https, socket, data), do: :ssl.send(socket, data)

  defp close_socket(:http, socket), do: :gen_tcp.close(socket)
  defp close_socket(:https, socket), do: :ssl.close(socket)

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(201), do: "Created"
  defp reason_phrase(204), do: "No Content"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(502), do: "Bad Gateway"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(504), do: "Gateway Timeout"
  defp reason_phrase(_), do: "Status"
end
