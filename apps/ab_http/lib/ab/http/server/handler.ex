defmodule AB.HTTP.Server.Handler do
  @moduledoc false
  # Hardened HTTP/1.1 ThousandIsland handler using Bandit's socket, adapter,
  # and WebSocket modules without leaking raw credentials to Bandit or
  # ThousandIsland telemetry or Logger metadata.
  #
  # Enforces:
  #   * Per-connection max_heap_size BEFORE reading any request bytes.
  #   * Raw transport recv for request head and keep-alive waits so
  #     `[:thousand_island, :connection, :recv | :async_recv]` never emit raw
  #     Authorization or Cookie bytes.
  #   * Total monotonic header deadline across all recv calls (blocks slowloris),
  #     rejecting excess leading blank lines and checking head/line byte caps
  #     BEFORE accepting a completed head.
  #   * Immediate connection close on >=400 responses and on unread request
  #     bodies so Bandit never drains unread chunked bodies past max_body_bytes.
  #   * Clean delegation to Bandit.WebSocket.Handler after WebSocket upgrades.

  use ThousandIsland.Handler

  alias AB.HTTP.Plug.BodyLimit
  alias AB.HTTP.Server.Transport
  alias AB.Observe.Label

  @default_header_timeout 15_000
  @default_max_head_bytes 24_576
  @head_slack_bytes 512
  @max_leading_blank_lines 2

  @impl ThousandIsland.Handler
  def handle_connection(socket, state) do
    Label.set(:http_connection, "http1")
    apply_heap_bound(state)
    conn_data = Bandit.SocketHelpers.conn_data(socket)
    state = Map.put(state, :conn_data, conn_data)
    process_next_request(<<>>, socket, state, true)
  end

  @impl ThousandIsland.Handler
  def handle_data(data, socket, %{delegate: mod, delegate_state: ds}) do
    data
    |> mod.handle_data(socket, ds)
    |> wrap_delegate_continuation(mod)
  end

  def handle_data(data, socket, state) do
    process_next_request(data, socket, state, false)
  end

  @impl ThousandIsland.Handler
  def handle_shutdown(socket, %{delegate: mod, delegate_state: ds}) do
    mod.handle_shutdown(socket, ds)
  end

  def handle_shutdown(_socket, _state), do: :ok

  @impl ThousandIsland.Handler
  def handle_close(socket, %{delegate: mod, delegate_state: ds}) do
    mod.handle_close(socket, ds)
  end

  def handle_close(_socket, _state), do: :ok

  @impl ThousandIsland.Handler
  def handle_timeout(socket, %{delegate: mod, delegate_state: ds}) do
    mod.handle_timeout(socket, ds)
  end

  def handle_timeout(_socket, _state), do: :ok

  @impl ThousandIsland.Handler
  def handle_error(error, socket, %{delegate: mod, delegate_state: ds}) do
    mod.handle_error(error, socket, ds)
  end

  def handle_error(_error, _socket, _state), do: :ok

  def handle_call(msg, from, {socket, %{delegate: mod, delegate_state: ds}}) do
    msg
    |> mod.handle_call(from, {socket, ds})
    |> wrap_genserver_result(mod)
  end

  def handle_call(_msg, _from, state), do: {:noreply, state}

  def handle_cast(msg, {socket, %{delegate: mod, delegate_state: ds}}) do
    msg
    |> mod.handle_cast({socket, ds})
    |> wrap_genserver_result(mod)
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  def handle_info(msg, {socket, %{delegate: mod, delegate_state: ds}}) do
    msg
    |> mod.handle_info({socket, ds})
    |> wrap_genserver_result(mod)
  end

  def handle_info({:plug_conn, :sent}, {socket, state}), do: {:noreply, {socket, state}}
  def handle_info({:EXIT, _pid, :normal}, {socket, state}), do: {:noreply, {socket, state}}
  def handle_info(_msg, {socket, state}), do: {:noreply, {socket, state}}

  defp process_next_request(initial_buffer, socket, state, first_request?) do
    header_timeout = header_timeout(socket, state)
    idle_timeout = socket.read_timeout || @default_header_timeout
    max_head_bytes = max_head_bytes(state)
    max_line_bytes = max_line_bytes(state)

    case read_request_head(
           socket,
           initial_buffer,
           idle_timeout,
           header_timeout,
           max_head_bytes,
           max_line_bytes
         ) do
      {:ok, full_buffer} ->
        run_http1_request(full_buffer, socket, state)

      :idle_timeout ->
        {:close, state}

      {:error, :header_timeout} ->
        if first_request? and initial_buffer == <<>> do
          {:close, state}
        else
          send_wire_error(socket, 408, "Request Timeout", "request_timeout")
          {:close, state}
        end

      {:error, :bad_request} ->
        send_wire_error(socket, 400, "Bad Request", "bad_request")
        {:close, state}

      {:error, :uri_too_long} ->
        send_wire_error(socket, 414, "URI Too Long", "uri_too_long")
        {:close, state}

      {:error, :headers_too_large} ->
        send_wire_error(
          socket,
          431,
          "Request Header Fields Too Large",
          "request_header_fields_too_large"
        )

        {:close, state}

      {:error, _reason} ->
        {:close, state}
    end
  end

  defp read_request_head(
         socket,
         <<>>,
         idle_timeout,
         header_timeout,
         max_head_bytes,
         max_line_bytes
       ) do
    case raw_recv(socket, idle_timeout) do
      {:ok, chunk} ->
        deadline_ms = System.monotonic_time(:millisecond) + header_timeout
        do_read_head(socket, chunk, deadline_ms, max_head_bytes, max_line_bytes, 0)

      {:error, :timeout} ->
        :idle_timeout

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_request_head(
         socket,
         buffer,
         _idle_timeout,
         header_timeout,
         max_head_bytes,
         max_line_bytes
       ) do
    deadline_ms = System.monotonic_time(:millisecond) + header_timeout
    do_read_head(socket, buffer, deadline_ms, max_head_bytes, max_line_bytes, 0)
  end

  defp do_read_head(socket, buffer, deadline_ms, max_head_bytes, max_line_bytes, blank_lines) do
    case strip_leading_blank_lines(buffer, blank_lines) do
      :too_many_blank_lines ->
        {:error, :bad_request}

      {:ok, trimmed, next_blank_lines} ->
        case head_split(trimmed) do
          {:complete, head_part} ->
            validate_head_sizes(head_part, max_head_bytes, max_line_bytes, trimmed)

          :incomplete ->
            cond do
              request_line_too_long?(trimmed, max_line_bytes) ->
                {:error, :uri_too_long}

              byte_size(trimmed) > max_head_bytes ->
                {:error, :headers_too_large}

              true ->
                remaining = deadline_ms - System.monotonic_time(:millisecond)

                if remaining <= 0 do
                  {:error, :header_timeout}
                else
                  case raw_recv(socket, remaining) do
                    {:ok, chunk} ->
                      do_read_head(
                        socket,
                        trimmed <> chunk,
                        deadline_ms,
                        max_head_bytes,
                        max_line_bytes,
                        next_blank_lines
                      )

                    {:error, :timeout} ->
                      {:error, :header_timeout}

                    {:error, reason} ->
                      {:error, reason}
                  end
                end
            end
        end
    end
  end

  # Use the underlying transport module directly instead of ThousandIsland.Socket.recv
  # so raw Authorization / Cookie header bytes are never published to telemetry.
  defp raw_recv(socket, timeout) do
    socket.transport_module.recv(socket.socket, 0, timeout)
  end

  defp strip_leading_blank_lines(_buffer, count) when count > @max_leading_blank_lines do
    :too_many_blank_lines
  end

  defp strip_leading_blank_lines(<<"\r\n", rest::binary>>, count) do
    strip_leading_blank_lines(rest, count + 1)
  end

  defp strip_leading_blank_lines(<<"\n", rest::binary>>, count) do
    strip_leading_blank_lines(rest, count + 1)
  end

  defp strip_leading_blank_lines(buffer, count), do: {:ok, buffer, count}

  defp head_split(<<>>), do: :incomplete

  defp head_split(buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      {pos, 4} ->
        {:complete, binary_part(buffer, 0, pos + 4)}

      :nomatch ->
        case :binary.match(buffer, "\n\n") do
          {pos, 2} -> {:complete, binary_part(buffer, 0, pos + 2)}
          :nomatch -> :incomplete
        end
    end
  end

  defp validate_head_sizes(head_part, max_head_bytes, max_line_bytes, full_buffer) do
    cond do
      request_line_too_long?(head_part, max_line_bytes) ->
        {:error, :uri_too_long}

      byte_size(head_part) > max_head_bytes ->
        {:error, :headers_too_large}

      true ->
        {:ok, full_buffer}
    end
  end

  defp request_line_too_long?(buffer, max_line_bytes) do
    case :binary.match(buffer, "\n") do
      {pos, 1} -> pos > max_line_bytes
      :nomatch -> byte_size(buffer) > max_line_bytes
    end
  end

  defp run_http1_request(buffer, socket, state) do
    transport = %Transport{
      socket: socket,
      buffer: buffer,
      opts: state.opts,
      close_after_response: request_limit_reached?(state)
    }

    case run_pipeline(transport, state.plug, state.conn_data, state.opts) do
      {:ok, next_transport} ->
        maybe_keepalive(next_transport, socket, state)

      {:error, _reason} ->
        {:close, state}

      {:upgrade, upgraded_transport, :websocket, opts} ->
        do_websocket_upgrade(socket, upgraded_transport.buffer, opts, state)
    end
  end

  defp run_pipeline(transport, plug, conn_data, opts) do
    with {:ok, method, request_target, headers, transport} <-
           Bandit.HTTPTransport.read_headers(transport) do
      conn = build_conn!(transport, method, request_target, headers, conn_data, opts)

      try do
        conn
        |> call_plug!(plug)
        |> unwrap_body_adapter()
        |> maybe_force_close(headers)
        |> maybe_upgrade!()
        |> case do
          {:no_upgrade, conn} ->
            %Plug.Conn{adapter: {_mod, adapter}} = commit_response!(conn)
            {:ok, adapter.transport}

          {:upgrade, %Plug.Conn{adapter: {_mod, adapter}}, protocol, upgrade_opts} ->
            {:upgrade, adapter.transport, protocol, upgrade_opts}
        end
      catch
        kind, value ->
          handle_error_response(kind, value, __STACKTRACE__, transport)
      end
    end
  rescue
    exception ->
      handle_error_response(:error, exception, __STACKTRACE__, transport)
  end

  defp build_conn!(transport, method, request_target, headers, {secure?, peer_address}, opts) do
    adapter = Bandit.Adapter.init(self(), transport, method, headers, opts)
    scheme = if secure?, do: "https", else: "http"
    version = Bandit.HTTPTransport.version(transport)
    {host, port} = determine_host_and_port!(scheme, version, request_target, headers)
    {path, query} = determine_path_and_query(request_target)
    uri = %URI{scheme: scheme, host: host, port: port, path: path, query: query}
    Plug.Conn.Adapter.conn({Bandit.Adapter, adapter}, method, uri, peer_address, headers)
  end

  defp determine_host_and_port!(scheme, :"HTTP/1.1", {_, target_host, target_port, _}, headers) do
    {header_host, header_port} = required_host_header!(headers)

    case target_host do
      nil ->
        {header_host, header_port || URI.default_port(scheme)}

      target_host ->
        {host, port} = parse_target_authority!(target_host, target_port)
        {host, port || URI.default_port(scheme)}
    end
  end

  defp determine_host_and_port!(scheme, :"HTTP/1.0", {_, nil, nil, _}, headers) do
    case Bandit.Headers.get_host_header(headers) do
      {:ok, nil} ->
        {"", URI.default_port(scheme)}

      {:ok, host_header} ->
        {host, port} = Bandit.Headers.parse_hostlike_header!(host_header)
        {host, port || URI.default_port(scheme)}

      {:error, reason} ->
        raise Bandit.HTTPError,
          message: "Unable to obtain host and port: #{reason}",
          plug_status: :bad_request
    end
  end

  defp determine_host_and_port!(scheme, _version, {_, host, port, _}, _headers) do
    {host, port} = parse_target_authority!(host, port)
    {host, port || URI.default_port(scheme)}
  end

  defp parse_target_authority!(host, port) do
    authority = if is_nil(port), do: host, else: [host, ":", to_string(port)]
    Bandit.Headers.parse_hostlike_header!(IO.iodata_to_binary(authority))
  rescue
    _error in Bandit.HTTPError ->
      raise Bandit.HTTPError,
        message: "Request target contains invalid host",
        plug_status: :bad_request
  end

  defp required_host_header!(headers) do
    case Bandit.Headers.get_host_header(headers) do
      {:ok, nil} ->
        raise Bandit.HTTPError, message: "No host header", plug_status: :bad_request

      {:ok, host_header} ->
        Bandit.Headers.parse_hostlike_header!(host_header)

      {:error, reason} ->
        raise Bandit.HTTPError,
          message: "Invalid host header: #{reason}",
          plug_status: :bad_request
    end
  end

  defp determine_path_and_query({_, _, _, :*}), do: {"*", nil}

  defp determine_path_and_query({_, _, _, path}) do
    path
    |> to_string()
    |> :binary.split("#")
    |> hd()
    |> :binary.split("?")
    |> case do
      [p, q] -> {p, q}
      [p] -> {p, nil}
    end
  end

  defp call_plug!(%Plug.Conn{} = conn, {plug, plug_opts}) when is_atom(plug) do
    case plug.call(conn, plug_opts) do
      %Plug.Conn{} = conn -> conn
      other -> raise "Expected #{plug}.call/2 to return %Plug.Conn{} but got: #{inspect(other)}"
    end
  end

  defp unwrap_body_adapter(%Plug.Conn{adapter: adapter} = conn) do
    %{conn | adapter: BodyLimit.Adapter.unwrap(adapter)}
  end

  # Never keep the connection open or drain unread request bodies after >=400
  # rejections OR when a request with a body (chunked or Content-Length > 0)
  # was not fully read by the plug (which would otherwise let Bandit drain up
  # to 8 MB bypassing max_body_bytes).
  defp maybe_force_close(%Plug.Conn{status: status, adapter: {mod, adapter}} = conn, headers) do
    error_status? = is_integer(status) and status >= 400
    unread_body? = has_request_body?(headers) and adapter.transport.read_state != :read

    if error_status? or unread_body? do
      transport = %{adapter.transport | keepalive: false, close_after_response: true}
      %{conn | adapter: {mod, %{adapter | transport: transport}}}
    else
      conn
    end
  end

  defp maybe_force_close(conn, _headers), do: conn

  defp has_request_body?(headers) do
    Enum.any?(headers, fn {name, value} ->
      case String.downcase(name, :ascii) do
        "transfer-encoding" -> true
        "content-length" -> String.trim(value) != "0"
        _ -> false
      end
    end)
  end

  defp maybe_upgrade!(
         %Plug.Conn{
           state: :upgraded,
           adapter:
             {_,
              %{upgrade: {:websocket, {websock, websock_opts, connection_opts}, websocket_opts}}}
         } = conn
       ) do
    case Bandit.WebSocket.Handshake.handshake(
           %{conn | state: :unset},
           connection_opts,
           websocket_opts
         ) do
      {:ok, conn, connection_opts} ->
        {:upgrade, conn, :websocket, {websock, websock_opts, connection_opts}}

      {:error, reason} ->
        raise Bandit.HTTPError, message: reason, plug_status: :bad_request
    end
  end

  defp maybe_upgrade!(conn), do: {:no_upgrade, conn}

  defp commit_response!(conn) do
    case conn do
      %Plug.Conn{state: :unset} ->
        raise Plug.Conn.NotSentError

      %Plug.Conn{state: :set} ->
        Plug.Conn.send_resp(conn)

      %Plug.Conn{state: :chunked, adapter: {mod, adapter}} ->
        adapter =
          case mod.chunk(adapter, "") do
            {:ok, _, adapter} -> adapter
            _ -> adapter
          end

        %{conn | adapter: {mod, adapter}}

      %Plug.Conn{} ->
        conn
    end
    |> then(fn %Plug.Conn{adapter: {mod, adapter}} = conn ->
      # Only let Bandit drain keepalive buffers when keepalive is still enabled.
      transport =
        if adapter.transport.keepalive and not adapter.transport.close_after_response do
          Bandit.HTTPTransport.ensure_completed(adapter.transport)
        else
          adapter.transport
        end

      %{conn | adapter: {mod, %{adapter | transport: transport}}}
    end)
  end

  defp handle_error_response(:error, %Plug.Conn.WrapperError{} = error, _stack, transport) do
    handle_error_response(error.kind, error.reason, error.stack, transport)
  end

  defp handle_error_response(kind, reason, stacktrace, transport) do
    normalized = Exception.normalize(kind, reason, stacktrace)
    Bandit.HTTPTransport.send_on_error(transport, normalized)
    {:error, normalized}
  end

  defp maybe_keepalive(transport, socket, state) do
    discard_sent_notifications()

    if !transport.close_after_response && transport.keepalive do
      if Keyword.get(state.opts.http_1, :clear_process_dict, true), do: clear_process_dict()
      requests_processed = Map.get(state, :requests_processed, 0) + 1
      gc_every = Keyword.get(state.opts.http_1, :gc_every_n_keepalive_requests, 5)
      if rem(requests_processed, gc_every) == 0, do: :erlang.garbage_collect()
      state = Map.put(state, :requests_processed, requests_processed)

      # Stay inside our synchronous raw_recv loop so ThousandIsland never puts
      # the socket into :active_once and emits raw bytes on :async_recv.
      next_buffer =
        if Bandit.SocketHelpers.iodata_empty?(transport.buffer),
          do: <<>>,
          else: IO.iodata_to_binary(transport.buffer)

      process_next_request(next_buffer, socket, state, false)
    else
      {:close, state}
    end
  end

  defp discard_sent_notifications do
    receive do
      {:plug_conn, :sent} -> discard_sent_notifications()
    after
      0 -> :ok
    end
  end

  defp request_limit_reached?(state) do
    requests_processed = Map.get(state, :requests_processed, 0) + 1
    request_limit = Keyword.get(state.opts.http_1, :max_requests, 0)
    request_limit != 0 && requests_processed >= request_limit
  end

  defp clear_process_dict do
    Process.get_keys()
    |> Enum.each(
      &if &1 not in ~w[$ancestors $initial_call $process_label]a, do: Process.delete(&1)
    )
  end

  # Delegate to Bandit.WebSocket.Handler inside a wrapper map so Bandit's
  # Map.take([:handler_module]) cannot strip our :delegate dispatch key.
  defp do_websocket_upgrade(socket, trailing_buffer, upgrade_opts, state) do
    :erlang.garbage_collect()

    ws_input = Map.put(state, :upgrade_opts, upgrade_opts)

    result =
      socket
      |> Bandit.WebSocket.Handler.handle_connection(ws_input)
      |> wrap_delegate_continuation(Bandit.WebSocket.Handler)

    if Bandit.SocketHelpers.iodata_empty?(trailing_buffer) do
      result
    else
      data = IO.iodata_to_binary(trailing_buffer)

      case result do
        {:continue, wrapped} ->
          handle_data(data, socket, wrapped)

        {:continue, wrapped, timeout_opt} ->
          case handle_data(data, socket, wrapped) do
            {:continue, next_wrapped} -> {:continue, next_wrapped, timeout_opt}
            other -> other
          end

        other ->
          other
      end
    end
  end

  defp wrap_delegate_continuation({:continue, ds}, mod),
    do: {:continue, %{delegate: mod, delegate_state: ds}}

  defp wrap_delegate_continuation({:continue, ds, opt}, mod),
    do: {:continue, %{delegate: mod, delegate_state: ds}, opt}

  defp wrap_delegate_continuation({:close, ds}, mod),
    do: {:close, %{delegate: mod, delegate_state: ds}}

  defp wrap_delegate_continuation({:error, reason, ds}, mod),
    do: {:error, reason, %{delegate: mod, delegate_state: ds}}

  defp wrap_genserver_result({:noreply, {socket, ds}}, mod),
    do: {:noreply, {socket, %{delegate: mod, delegate_state: ds}}}

  defp wrap_genserver_result({:noreply, {socket, ds}, extra}, mod),
    do: {:noreply, {socket, %{delegate: mod, delegate_state: ds}}, extra}

  defp wrap_genserver_result({:reply, reply, {socket, ds}}, mod),
    do: {:reply, reply, {socket, %{delegate: mod, delegate_state: ds}}}

  defp wrap_genserver_result({:reply, reply, {socket, ds}, extra}, mod),
    do: {:reply, reply, {socket, %{delegate: mod, delegate_state: ds}}, extra}

  defp wrap_genserver_result({:stop, reason, {socket, ds}}, mod),
    do: {:stop, reason, {socket, %{delegate: mod, delegate_state: ds}}}

  defp wrap_genserver_result({:stop, reason, reply, {socket, ds}}, mod),
    do: {:stop, reason, reply, {socket, %{delegate: mod, delegate_state: ds}}}

  defp apply_heap_bound(%{plug: {_mod, %{max_heap_words: words}}})
       when is_integer(words) and words > 0 do
    Process.flag(:max_heap_size, %{size: words, kill: true, error_logger: true})
  end

  defp apply_heap_bound(_state), do: :ok

  defp header_timeout(socket, %{plug: {_mod, %{header_timeout: timeout}}})
       when is_integer(timeout) and timeout > 0 do
    min(timeout, socket.read_timeout)
  end

  defp header_timeout(socket, _state) do
    socket.read_timeout || @default_header_timeout
  end

  defp max_line_bytes(%{opts: %{http_1: http_1}}) do
    Keyword.get(http_1, :max_request_line_length, 4_096)
  end

  defp max_line_bytes(_state), do: 4_096

  defp max_head_bytes(%{
         opts: %{http_1: http_1},
         plug: {_mod, %{header_limits: %{max_total_header_bytes: total}}}
       }) do
    Keyword.get(http_1, :max_request_line_length, 4_096) + total + @head_slack_bytes
  end

  defp max_head_bytes(_state), do: @default_max_head_bytes

  defp send_wire_error(socket, status, reason_phrase, code) do
    body = JSON.encode!(%{"error" => code})

    payload = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase,
      "\r\n",
      "connection: close\r\n",
      "cache-control: no-store\r\n",
      "content-type: application/json\r\n",
      "content-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ]

    _ = socket.transport_module.send(socket.socket, payload)
    :ok
  end
end
