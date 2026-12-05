defmodule AB.MCP.Server.HTTP do
  @moduledoc """
  Streamable HTTP MCP server mounted on `AB.HTTP.start_server/1` (Rung 17).

  Inherits Rung 14 loopback-only binding, Host-header DNS-rebinding refusal,
  request size limits, and constant-time SHA-256 per-session access token
  enforcement (or an OAuth 2.1 `:verify` callback when configured).

  Implements MCP Streamable HTTP (`2026-07-28`):
    * Refuses non-loopback `Origin` headers with `403 Forbidden`.
    * Enforces `MCP-Protocol-Version` when supplied.
    * Issues `MCP-Session-Id` on `initialize` and tracks session state in
      `AB.MCP.Server.SessionStore`.
    * Responds to `POST /mcp` with `application/json`, `text/event-stream`
      (when the client requests SSE via `Accept: text/event-stream`), or
      `202 Accepted` for JSON-RPC notifications.
    * Handles `DELETE /mcp` to terminate an active session (`204 No Content`).
  """

  @behaviour Plug

  import Plug.Conn

  alias AB.HTTP
  alias AB.HTTP.Plug.RequireToken
  alias AB.MCP.Protocol
  alias AB.MCP.Server.{Handler, SessionStore}

  @default_path "/mcp"

  @doc """
  Starts a supervised loopback `AB.HTTP.Server` serving the MCP Streamable HTTP
  Plug.

  MCP options (`:handler`, `:tools`, `:resources`, `:prompts`, `:server_info`,
  `:instructions`, `:path`, `:session_store`, `:prefer_sse`) are consumed by
  this module; all remaining options (such as `:id`, `:port`, `:token`,
  `:verify`) are forwarded to `AB.HTTP.start_server/1`.
  """
  @spec start_server(keyword()) :: DynamicSupervisor.on_start_child() | {:error, term()}
  def start_server(opts \\ []) when is_list(opts) do
    {mcp_keys, http_opts} =
      Keyword.split(opts, [
        :handler,
        :tools,
        :resources,
        :prompts,
        :server_info,
        :instructions,
        :path,
        :session_store,
        :prefer_sse,
        :verify
      ])

    handler =
      case Keyword.fetch(mcp_keys, :handler) do
        {:ok, %Handler{} = h} -> h
        :error -> Handler.new!(mcp_keys)
      end

    path = Keyword.get(mcp_keys, :path, @default_path)
    verify = Keyword.get(mcp_keys, :verify)

    plug_opts = [
      handler: handler,
      path: path,
      session_store: Keyword.get(mcp_keys, :session_store, SessionStore),
      prefer_sse: Keyword.get(mcp_keys, :prefer_sse, false),
      verify: verify
    ]

    http_opts =
      http_opts
      |> Keyword.put(:plug, {__MODULE__, plug_opts})
      |> Keyword.put_new(:port, 0)
      |> then(fn o ->
        if is_function(verify, 1),
          do: Keyword.update(o, :exempt_paths, [path], &[path | &1]),
          else: o
      end)

    HTTP.start_server(http_opts)
  end

  @doc "Stops a running MCP HTTP server."
  @spec stop_server(pid() | term()) :: :ok | {:error, :not_found}
  def stop_server(server), do: HTTP.stop_server(server)

  @impl Plug
  def init(opts) do
    handler =
      case Keyword.fetch(opts, :handler) do
        {:ok, %Handler{} = h} -> h
        :error -> Handler.new!(opts)
      end

    verify = Keyword.get(opts, :verify)

    require_token_cfg =
      if is_function(verify, 1), do: RequireToken.init(verify: verify, realm: "mcp"), else: nil

    %{
      handler: handler,
      path: Keyword.get(opts, :path, @default_path),
      session_store: Keyword.get(opts, :session_store, SessionStore),
      prefer_sse: Keyword.get(opts, :prefer_sse, false),
      require_token_cfg: require_token_cfg
    }
  end

  @impl Plug
  def call(%Plug.Conn{request_path: path} = conn, %{path: path} = cfg) do
    conn =
      if cfg.require_token_cfg do
        RequireToken.call(conn, cfg.require_token_cfg)
      else
        conn
      end

    if conn.halted do
      conn
    else
      with :ok <- check_origin(conn),
           :ok <- check_protocol_version_header(conn) do
        case conn.method do
          "POST" -> handle_post(conn, cfg)
          "DELETE" -> handle_delete(conn, cfg)
          "GET" -> send_json(conn, 405, %{"error" => "method_not_allowed"})
          _ -> send_json(conn, 405, %{"error" => "method_not_allowed"})
        end
      else
        {:error, :forbidden_origin} ->
          send_json(conn, 403, %{"error" => "forbidden_origin"})

        {:error, :unsupported_protocol_version} ->
          send_json(conn, 400, %{"error" => "unsupported_protocol_version"})
      end
    end
  end

  def call(conn, _cfg) do
    send_json(conn, 404, %{"error" => "not_found"})
  end

  defp handle_post(conn, cfg) do
    case read_body(conn, length: 2 * 1024 * 1024) do
      {:ok, body, conn} ->
        case Protocol.decode(body) do
          {:ok, message} ->
            dispatch_http_message(conn, cfg, message)

          {:error, {:parse_error, _}} ->
            err = Protocol.error(nil, Protocol.parse_error_code(), "Parse error")
            send_mcp_response(conn, 400, err, nil, cfg)

          {:error, :invalid_request} ->
            err = Protocol.error(nil, Protocol.invalid_request_code(), "Invalid Request")
            send_mcp_response(conn, 400, err, nil, cfg)
        end

      {:more, _partial, conn} ->
        send_json(conn, 413, %{"error" => "payload_too_large"})

      {:error, _reason} ->
        send_json(conn, 400, %{"error" => "invalid_body"})
    end
  end

  defp dispatch_http_message(conn, cfg, %{"method" => "initialize"} = message) do
    {response, next_handler} = Handler.handle_message(cfg.handler, message)

    case SessionStore.create(next_handler, cfg.session_store) do
      {:ok, session_id} ->
        conn = put_resp_header(conn, "mcp-session-id", session_id)
        conn = put_resp_header(conn, "mcp-protocol-version", next_handler.protocol_version)
        send_mcp_response(conn, 200, response, session_id, cfg)

      {:error, :max_sessions} ->
        send_json(conn, 503, %{"error" => "session_capacity_exceeded"})
    end
  end

  defp dispatch_http_message(conn, cfg, message) do
    case get_req_header(conn, "mcp-session-id") do
      [session_id] when byte_size(session_id) > 0 ->
        case SessionStore.fetch(session_id, cfg.session_store) do
          {:ok, handler} ->
            {response, next_handler} = Handler.handle_message(handler, message)
            :ok = SessionStore.update(session_id, next_handler, cfg.session_store)
            conn = put_resp_header(conn, "mcp-session-id", session_id)
            conn = put_resp_header(conn, "mcp-protocol-version", next_handler.protocol_version)

            if is_nil(response) do
              send_resp(conn, 202, "")
            else
              send_mcp_response(conn, 200, response, session_id, cfg)
            end

          {:error, :not_found} ->
            send_json(conn, 404, %{"error" => "unknown_session"})
        end

      _ ->
        # Allow stateless ping even without a session, require session otherwise
        if Map.get(message, "method") == "ping" do
          {response, _} = Handler.handle_message(cfg.handler, message)
          send_mcp_response(conn, 200, response, nil, cfg)
        else
          send_json(conn, 400, %{"error" => "missing_mcp_session_id"})
        end
    end
  end

  defp handle_delete(conn, cfg) do
    case get_req_header(conn, "mcp-session-id") do
      [session_id] when byte_size(session_id) > 0 ->
        case SessionStore.delete(session_id, cfg.session_store) do
          :ok -> send_resp(conn, 204, "")
          {:error, :not_found} -> send_json(conn, 404, %{"error" => "unknown_session"})
        end

      _ ->
        send_json(conn, 400, %{"error" => "missing_mcp_session_id"})
    end
  end

  defp send_mcp_response(conn, status, payload, _session_id, cfg) do
    {:ok, encoded} = Protocol.encode(payload)

    if sse_response?(conn, cfg) and status == 200 do
      sse_body = "event: message\ndata: #{encoded}\n\n"

      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(200, sse_body)
    else
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(status, encoded)
    end
  end

  defp sse_response?(conn, cfg) do
    accept =
      conn
      |> get_req_header("accept")
      |> Enum.join(",")
      |> String.downcase()

    wants_sse = String.contains?(accept, "text/event-stream")
    wants_json = String.contains?(accept, "application/json")

    (wants_sse and not wants_json) or (wants_sse and cfg.prefer_sse)
  end

  defp check_origin(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        :ok

      [origin] ->
        case URI.parse(origin) do
          %URI{scheme: scheme, host: host}
          when scheme in ["http", "https"] and host in ["127.0.0.1", "localhost", "::1"] ->
            :ok

          _ ->
            {:error, :forbidden_origin}
        end

      _ ->
        {:error, :forbidden_origin}
    end
  end

  defp check_protocol_version_header(conn) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] ->
        :ok

      [version] ->
        if Protocol.supported_version?(version),
          do: :ok,
          else: {:error, :unsupported_protocol_version}

      _ ->
        {:error, :unsupported_protocol_version}
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, JSON.encode!(body))
  end
end
