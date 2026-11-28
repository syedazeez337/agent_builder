defmodule AB.HTTP.Server.Transport do
  @moduledoc false
  # Hardened HTTP/1 transport implementing `Bandit.HTTPTransport` directly over
  # `socket.transport_module` instead of `ThousandIsland.Socket.recv/3`,
  # `send/2`, and `sendfile/4`.
  #
  # Bypassing ThousandIsland's instrumented read/write wrappers ensures raw
  # request bodies, pipelined authenticated requests, and response headers
  # (including Set-Cookie) are never published to ThousandIsland telemetry.
  #
  # Enforces a single total monotonic deadline (`body_deadline_ms`) across all
  # reads of a request body (fixed-length, chunked, and trailers) so slow
  # uploads cannot hold connection slots past `read_timeout` (weather W8, B8).

  defstruct socket: nil,
            buffer: <<>>,
            read_state: :unread,
            write_state: :unsent,
            unread_content_length: nil,
            body_encoding: nil,
            version: :"HTTP/1.1",
            method: nil,
            send_buffer: nil,
            request_connection_header: nil,
            close_after_response: false,
            keepalive: nil,
            body_deadline_ms: nil,
            opts: %{}

  @type read_state :: :unread | :headers_read | :read
  @type write_state :: :unsent | :writing | :chunking | :chunk_streaming | :sent

  @type t :: %__MODULE__{
          socket: ThousandIsland.Socket.t() | nil,
          buffer: iodata(),
          read_state: read_state(),
          write_state: write_state(),
          unread_content_length: non_neg_integer() | nil,
          body_encoding: nil | binary(),
          version: :"HTTP/1.1" | :"HTTP/1.0",
          method: String.t() | nil,
          send_buffer: iodata() | nil,
          request_connection_header: binary() | nil,
          close_after_response: boolean(),
          keepalive: boolean() | nil,
          body_deadline_ms: integer() | nil,
          opts: map()
        }

  defimpl Bandit.HTTPTransport do
    import Bandit.Headers, only: [is_tchar: 1]

    @default_read_timeout 15_000
    @max_chunk_size_byte_count 16

    def peer_data(%@for{} = transport), do: Bandit.SocketHelpers.peer_data(transport.socket)

    def sock_data(%@for{} = transport), do: Bandit.SocketHelpers.sock_data(transport.socket)

    def ssl_data(%@for{} = transport), do: Bandit.SocketHelpers.ssl_data(transport.socket)

    def version(%@for{} = transport), do: transport.version

    def read_headers(%@for{read_state: :unread} = transport) do
      # Handler already buffered the complete request head using raw recv.
      # Passing socket: nil guarantees Bandit.HTTP1.Socket parses strictly from
      # memory and can never invoke ThousandIsland.Socket.recv.
      parser_socket = %Bandit.HTTP1.Socket{
        socket: nil,
        buffer: transport.buffer,
        opts: transport.opts,
        close_after_response: transport.close_after_response
      }

      {:ok, method, request_target, headers, parsed} =
        Bandit.HTTPTransport.read_headers(parser_socket)

      read_timeout =
        case transport.socket.read_timeout do
          ms when is_integer(ms) and ms > 0 -> ms
          _ -> @default_read_timeout
        end

      body_deadline_ms = System.monotonic_time(:millisecond) + read_timeout

      next_transport = %{
        transport
        | buffer: parsed.buffer,
          read_state: parsed.read_state,
          unread_content_length: parsed.unread_content_length,
          body_encoding: parsed.body_encoding,
          version: parsed.version,
          method: method,
          request_connection_header: parsed.request_connection_header,
          body_deadline_ms: body_deadline_ms
      }

      {:ok, method, request_target, headers, next_transport}
    end

    def read_data(%@for{read_state: :headers_read, unread_content_length: len} = tr, opts)
        when is_integer(len) do
      deadline_ms = effective_deadline(tr.body_deadline_ms, opts)
      to_read = min(len, Keyword.get(opts, :length, 8_000_000))
      read_size = Keyword.get(opts, :read_length, 1_000_000)

      {body, buffer} = read_exactly!(tr.socket, tr.buffer, to_read, read_size, deadline_ms)

      remaining_unread = len - IO.iodata_length(body)
      tr = %{tr | buffer: buffer, unread_content_length: remaining_unread}

      if remaining_unread == 0 do
        {:ok, body, %{tr | read_state: :read}}
      else
        {:more, body, tr}
      end
    end

    def read_data(%@for{read_state: :headers_read, body_encoding: "chunked"} = transport, opts) do
      deadline_ms = effective_deadline(transport.body_deadline_ms, opts)

      case do_read_chunked_data!(
             transport.socket,
             transport.buffer,
             <<>>,
             0,
             transport.opts,
             opts,
             deadline_ms
           ) do
        {:ok, body, buffer} ->
          {:ok, body, %{transport | read_state: :read, buffer: buffer}}

        {:more, body, buffer} ->
          {:more, body, %{transport | buffer: buffer}}
      end
    end

    def read_data(%@for{read_state: :headers_read, body_encoding: body_encoding}, _opts)
        when not is_nil(body_encoding) do
      request_error!("Unsupported transfer-encoding")
    end

    def read_data(%@for{} = transport, _opts), do: {:ok, <<>>, transport}

    def send_headers(%@for{write_state: :unsent} = transport, status, headers, body_disposition) do
      resp_line = "#{transport.version} #{status} #{Plug.Conn.Status.reason_phrase(status)}\r\n"

      {headers, transport} = handle_keepalive(status, headers, transport)
      headers = remove_http_1_0_transfer_encoding(headers, transport)
      has_content_length = Bandit.Headers.get_header(headers, "content-length") != nil

      transport =
        if transport.method == "CONNECT" and status in 200..299 do
          %{transport | keepalive: false}
        else
          transport
        end

      case body_disposition do
        :raw ->
          send_buffer = [resp_line | encode_headers(headers)]
          %{transport | write_state: :writing, send_buffer: send_buffer}

        :chunk_encoded when not has_content_length and transport.version == :"HTTP/1.0" ->
          headers =
            [{"connection", "close"} | Enum.reject(headers, &(elem(&1, 0) == "connection"))]

          raw_send!(transport.socket, [resp_line | encode_headers(headers)])
          %{transport | write_state: :chunk_streaming, keepalive: false}

        :chunk_encoded when not has_content_length ->
          headers = [{"transfer-encoding", "chunked"} | headers]
          raw_send!(transport.socket, [resp_line | encode_headers(headers)])
          %{transport | write_state: :chunking}

        :chunk_encoded when has_content_length ->
          raw_send!(transport.socket, [resp_line | encode_headers(headers)])
          %{transport | write_state: :chunk_streaming}

        :no_body ->
          raw_send!(transport.socket, [resp_line | encode_headers(headers)])
          %{transport | write_state: :sent}

        :inform ->
          raw_send!(transport.socket, [resp_line | encode_headers(headers)])
          %{transport | write_state: :unsent}
      end
    end

    def send_data(%@for{write_state: :writing} = transport, data, end_request) do
      raw_send!(transport.socket, [transport.send_buffer, data])
      write_state = if end_request, do: :sent, else: :writing
      %{transport | write_state: write_state, send_buffer: []}
    end

    def send_data(%@for{write_state: :chunking} = transport, data, end_request) do
      byte_size = IO.iodata_length(data)
      raw_send!(transport.socket, [Integer.to_string(byte_size, 16), "\r\n", data, "\r\n"])
      write_state = if end_request, do: :sent, else: :chunking
      %{transport | write_state: write_state}
    end

    def send_data(%@for{write_state: :chunk_streaming} = transport, data, end_request) do
      raw_send!(transport.socket, data)
      write_state = if end_request, do: :sent, else: :chunk_streaming
      %{transport | write_state: write_state}
    end

    def sendfile(%@for{write_state: :writing} = transport, path, offset, length) do
      raw_send!(transport.socket, transport.send_buffer)

      case transport.socket.transport_module.sendfile(
             transport.socket.socket,
             path,
             offset,
             length
           ) do
        {:ok, _bytes_written} -> %{transport | write_state: :sent, send_buffer: []}
        {:error, reason} -> socket_error!(reason)
      end
    end

    def ensure_completed(%@for{read_state: :read} = transport), do: transport
    def ensure_completed(%@for{keepalive: false} = transport), do: transport

    def ensure_completed(%@for{} = transport) do
      case read_data(transport, []) do
        {:ok, _data, transport} -> transport
        {:more, _data, _transport} -> request_error!("Unable to read remaining data in body")
      end
    rescue
      e in [Bandit.HTTPError] ->
        if e.plug_status == :request_timeout do
          handle_timeout_with_disconnect_check!(transport.socket)
        else
          reraise e, __STACKTRACE__
        end
    end

    def supported_upgrade?(%@for{}, protocol), do: protocol == :websocket

    def send_on_error(%@for{}, %Bandit.TransportError{}), do: :ok

    def send_on_error(%@for{write_state: state} = transport, _error) when state != :unsent do
      transport
    end

    def send_on_error(%@for{} = transport, error) do
      receive do
        {:plug_conn, :sent} ->
          %{transport | write_state: :sent}
      after
        0 ->
          status = error |> Plug.Exception.status() |> Plug.Conn.Status.code()
          headers = [{"connection", "close"}]
          headers = if status in 400..599, do: [{"content-length", "0"} | headers], else: headers
          headers = [Bandit.Clock.date_header() | headers]

          try do
            send_headers(transport, status, headers, :no_body)
          rescue
            _e in [Bandit.TransportError, Bandit.HTTPError] -> :ok
          end
      end
    end

    defp effective_deadline(body_deadline_ms, opts) do
      now = System.monotonic_time(:millisecond)

      case Keyword.get(opts, :read_timeout) do
        ms when is_integer(ms) and ms > 0 ->
          call_deadline = now + ms

          if is_integer(body_deadline_ms) do
            min(body_deadline_ms, call_deadline)
          else
            call_deadline
          end

        _ ->
          body_deadline_ms || now + @default_read_timeout
      end
    end

    defp do_read_chunked_data!(socket, buffer, body, body_len, http_opts, opts, deadline_ms) do
      max_to_read = Keyword.get(opts, :length, 8_000_000) - body_len

      if max_to_read <= 0 do
        {:more, body, buffer}
      else
        do_read_next_chunk!(
          socket,
          buffer,
          body,
          body_len,
          max_to_read,
          http_opts,
          opts,
          deadline_ms
        )
      end
    end

    defp do_read_next_chunk!(
           socket,
           buffer,
           body,
           body_len,
           max_to_read,
           http_opts,
           opts,
           deadline_ms
         ) do
      case do_read_chunk!(socket, buffer, max_to_read, http_opts, opts, deadline_ms) do
        {:done, rest} ->
          {:ok, body, rest}

        {:chunk, chunk, rest} ->
          chunk_len = IO.iodata_length(chunk)

          body =
            if chunk_len >= byte_size(body) do
              IO.iodata_to_binary([body, chunk])
            else
              append_iodata(body, chunk)
            end

          if chunk_len < max_to_read do
            do_read_chunked_data!(
              socket,
              rest,
              body,
              body_len + chunk_len,
              http_opts,
              opts,
              deadline_ms
            )
          else
            {:more, body, rest}
          end
      end
    end

    defp append_iodata(body, data) when is_binary(data), do: <<body::binary, data::binary>>
    defp append_iodata(body, []), do: body

    defp append_iodata(body, [head | tail]) do
      body |> append_iodata(head) |> append_iodata(tail)
    end

    defp do_read_chunk!(socket, buffer, max_to_read, http_opts, opts, deadline_ms) do
      case do_read_chunk_size!(socket, buffer, deadline_ms) do
        {0, rest} ->
          rest = do_read_trailers!(socket, rest, http_opts, deadline_ms)
          {:done, rest}

        {chunk_size, rest} ->
          to_read = min(chunk_size, max_to_read)
          read_size = Keyword.get(opts, :read_length, 1_000_000)

          {to_return, rest} = read_exactly!(socket, rest, to_read, read_size, deadline_ms)

          case chunk_size - to_read do
            0 ->
              {newline, rest} = read_exactly!(socket, rest, 2, read_size, deadline_ms)

              if IO.iodata_to_binary(newline) != "\r\n" do
                request_error!("Malformed chunked encoding request body")
              end

              {:chunk, to_return, rest}

            remaining when remaining > 0 ->
              {:chunk, to_return, Integer.to_string(remaining, 16) <> "\r\n" <> rest}
          end
      end
    end

    defp do_read_trailers!(socket, buffer, http_opts, deadline_ms) do
      packet_size = Keyword.get(http_opts.http_1, :max_header_length, 10_000)
      max_header_count = Keyword.get(http_opts.http_1, :max_header_count, 50)
      do_read_trailers_loop!(socket, buffer, packet_size, max_header_count, 0, deadline_ms)
    end

    defp do_read_trailers_loop!(
           socket,
           buffer,
           packet_size,
           max_header_count,
           header_count,
           deadline_ms
         ) do
      case :erlang.decode_packet(:httph_bin, buffer, packet_size: packet_size) do
        {:more, _len} ->
          chunk = read_available!(socket, deadline_ms)

          do_read_trailers_loop!(
            socket,
            buffer <> chunk,
            packet_size,
            max_header_count,
            header_count,
            deadline_ms
          )

        {:ok, {:http_header, _, _header, _, value}, rest} ->
          validate_crlf_line_ending!(buffer, rest)
          value = trim_trailing_ows(value)
          validate_field_value!(value)
          next_count = header_count + 1

          if next_count <= max_header_count do
            do_read_trailers_loop!(
              socket,
              rest,
              packet_size,
              max_header_count,
              next_count,
              deadline_ms
            )
          else
            request_error!("Too many headers", :request_header_fields_too_large)
          end

        {:ok, :http_eoh, rest} ->
          validate_crlf_line_ending!(buffer, rest)
          rest

        {:ok, {:http_error, reason}, _rest} ->
          request_error!("Header read HTTP error: #{inspect(reason)}")

        {:error, :invalid} ->
          request_error!("Header too long", :request_header_fields_too_large)

        {:error, reason} ->
          request_error!("Header read unknown error: #{inspect(reason)}")
      end
    end

    defp validate_crlf_line_ending!(buffer, rest) do
      line_length = byte_size(buffer) - byte_size(rest)

      if line_length >= 2 and binary_part(buffer, line_length - 2, 2) == "\r\n" do
        :ok
      else
        request_error!("Trailer section line does not end in CRLF (RFC9112§7.1.2)")
      end
    end

    defp trim_trailing_ows(value) do
      size = byte_size(value)

      if size > 0 and :binary.at(value, size - 1) in [?\s, ?\t] do
        trim_trailing_ows(binary_part(value, 0, size - 1))
      else
        value
      end
    end

    defp validate_field_value!(value) do
      if Bandit.Headers.field_value_valid?(value) do
        :ok
      else
        request_error!("Field value contains invalid characters (RFC9110§5.5)")
      end
    end

    defp do_read_chunk_size!(socket, buffer, deadline_ms)
         when byte_size(buffer) < @max_chunk_size_byte_count do
      case :binary.match(buffer, "\r\n") do
        {chunk_size_size, 2} ->
          do_parse_chunk_size(buffer, chunk_size_size)

        :nomatch ->
          more = read_available!(socket, deadline_ms)
          do_read_chunk_size!(socket, buffer <> more, deadline_ms)
      end
    end

    defp do_read_chunk_size!(_socket, buffer, _deadline_ms) do
      case :binary.match(buffer, "\r\n", [{:scope, {0, @max_chunk_size_byte_count}}]) do
        {chunk_size_size, 2} ->
          do_parse_chunk_size(buffer, chunk_size_size)

        :nomatch ->
          request_error!(
            "Was not able to parse a chunk size less than #{@max_chunk_size_byte_count} octets"
          )
      end
    end

    defp do_parse_chunk_size(buffer, chunk_size_size) do
      <<chunk_size_line::binary-size(^chunk_size_size), "\r\n", rest::binary>> = buffer
      {chunk_size, chunk_ext} = split_chunk_size_line(chunk_size_line, 0)
      chunk_size = parse_chunk_size!(chunk_size)

      unless valid_chunk_ext?(chunk_ext) do
        request_error!("Invalid chunk extension (RFC9112§7.1.1)")
      end

      {chunk_size, rest}
    end

    defp split_chunk_size_line(line, count) do
      case line do
        <<_::binary-size(^count), digit, _::binary>>
        when digit in ?0..?9 or digit in ?a..?f or digit in ?A..?F ->
          split_chunk_size_line(line, count + 1)

        <<chunk_size::binary-size(^count), chunk_ext::binary>> ->
          {chunk_size, chunk_ext}
      end
    end

    defp parse_chunk_size!(<<>>), do: request_error!("Unable to parse chunk size")
    defp parse_chunk_size!(chunk_size), do: String.to_integer(chunk_size, 16)

    defp valid_chunk_ext?(<<>>), do: true

    defp valid_chunk_ext?(chunk_ext) do
      case skip_bws(chunk_ext) do
        ";" <> rest -> rest |> skip_bws() |> valid_chunk_ext_name?()
        _ -> false
      end
    end

    defp valid_chunk_ext_name?(<<char, _::binary>> = chunk_ext) when is_tchar(char) do
      rest = skip_token(chunk_ext)

      case skip_bws(rest) do
        "=" <> value -> value |> skip_bws() |> valid_chunk_ext_val?()
        _ -> valid_chunk_ext?(rest)
      end
    end

    defp valid_chunk_ext_name?(_chunk_ext), do: false

    defp valid_chunk_ext_val?(<<?", rest::binary>>), do: valid_quoted_string_rest?(rest)

    defp valid_chunk_ext_val?(<<char, _::binary>> = chunk_ext) when is_tchar(char),
      do: chunk_ext |> skip_token() |> valid_chunk_ext?()

    defp valid_chunk_ext_val?(_chunk_ext), do: false

    defp valid_quoted_string_rest?(<<?", rest::binary>>), do: valid_chunk_ext?(rest)

    defp valid_quoted_string_rest?(<<?\\, char, rest::binary>>)
         when char == ?\t or char in 0x20..0x7E or char in 0x80..0xFF,
         do: valid_quoted_string_rest?(rest)

    defp valid_quoted_string_rest?(<<char, rest::binary>>)
         when char == ?\t or char in 0x20..0x21 or char in 0x23..0x5B or char in 0x5D..0x7E or
                char in 0x80..0xFF,
         do: valid_quoted_string_rest?(rest)

    defp valid_quoted_string_rest?(_chunk_ext), do: false

    defp skip_bws(<<char, rest::binary>>) when char in [?\s, ?\t], do: skip_bws(rest)
    defp skip_bws(rest), do: rest

    defp skip_token(<<char, rest::binary>>) when is_tchar(char), do: skip_token(rest)
    defp skip_token(rest), do: rest

    defp read_available!(socket, deadline_ms) do
      remaining = deadline_ms - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        handle_timeout_with_disconnect_check!(socket)
      else
        case raw_recv(socket, 0, remaining) do
          {:ok, chunk} when byte_size(chunk) > 0 -> chunk
          {:ok, <<>>} -> handle_timeout_with_disconnect_check!(socket)
          {:error, :timeout} -> handle_timeout_with_disconnect_check!(socket)
          {:error, reason} -> socket_error!(reason)
        end
      end
    end

    defp read_exactly!(socket, buffer, to_read, read_size, deadline_ms) when to_read >= 0 do
      case to_read - IO.iodata_length(buffer) do
        0 ->
          {buffer, <<>>}

        bytes_still_to_read when bytes_still_to_read < 0 ->
          <<to_return::binary-size(^to_read), rest::binary>> = IO.iodata_to_binary(buffer)
          {to_return, rest}

        bytes_still_to_read when bytes_still_to_read > 0 ->
          remaining = deadline_ms - System.monotonic_time(:millisecond)

          if remaining <= 0 do
            handle_timeout_with_disconnect_check!(socket)
          else
            actual_read_size = min(bytes_still_to_read, read_size)

            case raw_recv(socket, actual_read_size, remaining) do
              {:ok, data} when byte_size(data) > 0 ->
                read_exactly!(socket, [buffer, data], to_read, read_size, deadline_ms)

              {:ok, <<>>} ->
                handle_timeout_with_disconnect_check!(socket)

              {:error, :timeout} ->
                handle_timeout_with_disconnect_check!(socket)

              {:error, reason} ->
                socket_error!(reason)
            end
          end
      end
    end

    defp handle_timeout_with_disconnect_check!(socket) do
      case raw_recv(socket, 0, 0) do
        {:error, :timeout} ->
          request_error!("Read timeout", :request_timeout)

        {:error, reason} ->
          socket_error!(reason)

        {:ok, _data} ->
          request_error!("Body read timeout", :request_timeout)
      end
    end

    defp raw_recv(socket, length, timeout) do
      socket.transport_module.recv(socket.socket, length, timeout)
    end

    defp raw_send!(socket, payload) do
      case socket.transport_module.send(socket.socket, payload) do
        :ok ->
          :ok

        {:error, reason} ->
          send(self(), {:plug_conn, :sent})
          socket_error!(reason)
      end
    end

    defp remove_http_1_0_transfer_encoding(headers, %@for{version: :"HTTP/1.0"}) do
      Enum.reject(headers, &(elem(&1, 0) == "transfer-encoding"))
    end

    defp remove_http_1_0_transfer_encoding(headers, _transport), do: headers

    defp handle_keepalive(status, headers, transport) do
      req_conn = transport.request_connection_header
      resp_conn = safe_downcase(Bandit.Headers.get_header(headers, "connection"))

      cond do
        status in 100..199 ->
          {headers, transport}

        transport.close_after_response ->
          headers =
            [{"connection", "close"} | Enum.reject(headers, &(elem(&1, 0) == "connection"))]

          {headers, %{transport | keepalive: false}}

        Bandit.Headers.token_list_member?(req_conn, "close") ||
            Bandit.Headers.token_list_member?(resp_conn, "close") ->
          headers =
            if Bandit.Headers.token_list_member?(resp_conn, "close") do
              headers
            else
              [{"connection", "close"} | Enum.reject(headers, &(elem(&1, 0) == "connection"))]
            end

          {headers, %{transport | keepalive: false}}

        transport.version == :"HTTP/1.1" ->
          {headers, %{transport | keepalive: true}}

        transport.version == :"HTTP/1.0" &&
            Bandit.Headers.token_list_member?(req_conn, "keep-alive") ->
          {[{"connection", "keep-alive"} | headers], %{transport | keepalive: true}}

        true ->
          {[{"connection", "close"} | headers], %{transport | keepalive: false}}
      end
    end

    defp safe_downcase(str) when is_binary(str), do: String.downcase(str, :ascii)
    defp safe_downcase(str), do: str

    defp encode_headers(headers) do
      [Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end), "\r\n"]
    end

    defp request_error!(reason, plug_status \\ :bad_request) do
      raise Bandit.HTTPError, message: to_string(reason), plug_status: plug_status
    end

    defp socket_error!(reason) do
      raise Bandit.TransportError, message: "Unrecoverable error: #{reason}", error: reason
    end
  end
end
