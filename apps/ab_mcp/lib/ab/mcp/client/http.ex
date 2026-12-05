defmodule AB.MCP.Client.HTTP do
  @moduledoc """
  MCP client over Streamable HTTP backed by `AB.HTTPC` and
  `AB.HTTPC.SSE.Parser` (Rung 17, pinned protocol revision `2026-07-28`).

  Sends JSON-RPC 2.0 payloads over HTTP POST with `MCP-Protocol-Version`,
  optional `Authorization: Bearer <token>`, and `MCP-Session-Id` tracking.
  Handles both `application/json` and `text/event-stream` (SSE) responses plus
  `202 Accepted` for notifications, and issues `DELETE` on `close/1` to
  terminate the remote session cleanly.
  """

  use GenServer

  alias AB.HTTPC
  alias AB.HTTPC.Response
  alias AB.HTTPC.SSE.Parser
  alias AB.MCP.Protocol

  @default_timeout 15_000

  @type client :: GenServer.server()

  @doc """
  Starts a Streamable HTTP MCP client.

  Options:
    * `:url` (required) - full endpoint URL (e.g., `"http://127.0.0.1:4100/mcp"`)
    * `:token` - optional bearer access token (sent as `Authorization: Bearer ...`)
    * `:headers` - optional extra `{name, value}` request headers
    * `:httpc` - optional `AB.HTTPC` behaviour module (defaults to `AB.HTTPC`)
    * `:client_info` - `%{"name" => ..., "version" => ...}`
    * `:protocol_version` - requested MCP version (default `"2026-07-28"`)
    * `:accept` - custom `Accept` header (default `"application/json, text/event-stream"`)
    * `:name` - optional GenServer name
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @doc "Performs the MCP `initialize` handshake and sends `notifications/initialized`."
  @spec initialize(client(), keyword()) :: {:ok, map()} | {:error, term()}
  def initialize(client, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(client, {:initialize, timeout}, timeout + 2_000)
  end

  @doc "Sends an MCP `ping` request."
  @spec ping(client(), keyword()) :: {:ok, map()} | {:error, term()}
  def ping(client, opts \\ []), do: request(client, "ping", %{}, opts)

  @doc "Lists tools exposed by the remote MCP server (`tools/list`)."
  @spec list_tools(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(client, opts \\ []) do
    case request(client, "tools/list", %{}, opts) do
      {:ok, %{"tools" => tools}} when is_list(tools) -> {:ok, tools}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Invokes a tool on the remote MCP server (`tools/call`)."
  @spec call_tool(client(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def call_tool(client, name, arguments \\ %{}, opts \\ [])
      when is_binary(name) and is_map(arguments) do
    request(client, "tools/call", %{"name" => name, "arguments" => arguments}, opts)
  end

  @doc "Lists resources exposed by the remote MCP server (`resources/list`)."
  @spec list_resources(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_resources(client, opts \\ []) do
    case request(client, "resources/list", %{}, opts) do
      {:ok, %{"resources" => resources}} when is_list(resources) -> {:ok, resources}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Reads a resource by URI (`resources/read`)."
  @spec read_resource(client(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_resource(client, uri, opts \\ []) when is_binary(uri) do
    request(client, "resources/read", %{"uri" => uri}, opts)
  end

  @doc "Lists prompts exposed by the remote MCP server (`prompts/list`)."
  @spec list_prompts(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_prompts(client, opts \\ []) do
    case request(client, "prompts/list", %{}, opts) do
      {:ok, %{"prompts" => prompts}} when is_list(prompts) -> {:ok, prompts}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Sends an arbitrary JSON-RPC 2.0 request over Streamable HTTP POST."
  @spec request(client(), String.t(), map() | nil, keyword()) :: {:ok, term()} | {:error, term()}
  def request(client, method, params \\ nil, opts \\ []) when is_binary(method) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(client, {:request, method, params, timeout}, timeout + 2_000)
  end

  @doc "Returns the current `MCP-Session-Id` assigned by the server, if any."
  @spec session_id(client()) :: String.t() | nil
  def session_id(client), do: GenServer.call(client, :session_id)

  @doc "Terminates the remote session via HTTP `DELETE` (best effort) and stops the client."
  @spec close(client()) :: :ok
  def close(client) do
    _ = GenServer.call(client, :terminate_session, 5_000)
    GenServer.stop(client, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    url = Keyword.fetch!(opts, :url)

    state = %{
      url: url,
      token: Keyword.get(opts, :token),
      headers: Keyword.get(opts, :headers, []),
      httpc: Keyword.get(opts, :httpc, HTTPC),
      accept: Keyword.get(opts, :accept, "application/json, text/event-stream"),
      protocol_version: Keyword.get(opts, :protocol_version, Protocol.protocol_version()),
      negotiated_version: nil,
      client_info:
        Keyword.get(opts, :client_info, %{"name" => "agent_builder", "version" => "0.1.0"}),
      session_id: nil,
      next_id: 1
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:session_id, _from, state) do
    {:reply, state.session_id, state}
  end

  def handle_call(:terminate_session, _from, %{session_id: nil} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:terminate_session, _from, state) do
    _ =
      state.httpc.request(
        [
          method: :delete,
          url: state.url,
          headers: build_headers(state, false),
          request_timeout: 5_000
        ],
        []
      )

    {:reply, :ok, %{state | session_id: nil}}
  end

  def handle_call({:initialize, timeout}, _from, state) do
    params = %{
      "protocolVersion" => state.protocol_version,
      "capabilities" => %{},
      "clientInfo" => state.client_info
    }

    case do_post_request(state, "initialize", params, timeout) do
      {:ok, result, next_state} ->
        negotiated = Map.get(result, "protocolVersion", next_state.protocol_version)
        next_state = %{next_state | negotiated_version: negotiated}
        _ = do_post_notification(next_state, "notifications/initialized", nil, 5_000)
        {:reply, {:ok, result}, next_state}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}
    end
  end

  def handle_call({:request, method, params, timeout}, _from, state) do
    case do_post_request(state, method, params, timeout) do
      {:ok, result, next_state} -> {:reply, {:ok, result}, next_state}
      {:error, reason, next_state} -> {:reply, {:error, reason}, next_state}
    end
  end

  defp do_post_request(state, method, params, timeout) do
    id = state.next_id
    state = %{state | next_id: id + 1}
    payload = Protocol.request(id, method, params)

    with {:ok, body} <- Protocol.encode(payload),
         {:ok, %Response{} = resp} <-
           state.httpc.request(
             [
               method: :post,
               url: state.url,
               headers: build_headers(state, true),
               body: body,
               request_timeout: timeout
             ],
             []
           ) do
      next_state = maybe_capture_session(state, resp)
      parse_http_response(resp, id, next_state)
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp do_post_notification(state, method, params, timeout) do
    payload = Protocol.notification(method, params)

    with {:ok, body} <- Protocol.encode(payload) do
      state.httpc.request(
        [
          method: :post,
          url: state.url,
          headers: build_headers(state, true),
          body: body,
          request_timeout: timeout
        ],
        []
      )
    end
  end

  defp parse_http_response(%Response{status: status} = resp, id, state) when status in 200..299 do
    content_type = (Response.get_header_value(resp, "content-type") || "") |> String.downcase()

    cond do
      String.contains?(content_type, "text/event-stream") ->
        parse_sse_response(resp.body, id, state)

      true ->
        case Protocol.decode(resp.body) do
          {:ok, msg} -> deliver_message(msg, state)
          {:error, reason} -> {:error, reason, state}
        end
    end
  end

  defp parse_http_response(%Response{status: status, body: body}, _id, state) do
    {:error, {:http_status, status, body}, state}
  end

  defp parse_sse_response(body, id, state) do
    parser = Parser.new()

    with {:ok, events, parser} <- Parser.feed(parser, body),
         {:ok, trailing, _parser} <- Parser.finish(parser) do
      all_events = events ++ trailing

      matched =
        Enum.find_value(all_events, fn event ->
          case Protocol.decode(event.data) do
            {:ok, %{"id" => ^id} = msg} -> {:ok, msg}
            _ -> nil
          end
        end)

      case matched do
        {:ok, msg} -> deliver_message(msg, state)
        nil -> {:error, :no_matching_sse_response, state}
      end
    else
      {:error, reason} -> {:error, {:sse_parse_error, reason}, state}
    end
  end

  defp deliver_message(%{"result" => result}, state), do: {:ok, result, state}

  defp deliver_message(%{"error" => %{"code" => code, "message" => message} = err}, state) do
    {:error, {:mcp_error, code, message, Map.get(err, "data")}, state}
  end

  defp deliver_message(other, state), do: {:error, {:invalid_response, other}, state}

  defp maybe_capture_session(state, resp) do
    case Response.get_header_value(resp, "mcp-session-id") do
      sid when is_binary(sid) and byte_size(sid) > 0 -> %{state | session_id: sid}
      _ -> state
    end
  end

  defp build_headers(state, include_content_type?) do
    version = state.negotiated_version || state.protocol_version

    base =
      [
        {"accept", state.accept},
        {"mcp-protocol-version", version}
      ] ++
        if(include_content_type?, do: [{"content-type", "application/json"}], else: []) ++
        if(is_binary(state.token), do: [{"authorization", "Bearer #{state.token}"}], else: []) ++
        if(is_binary(state.session_id), do: [{"mcp-session-id", state.session_id}], else: [])

    base ++ state.headers
  end
end
