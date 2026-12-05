defmodule AB.MCP.HTTPTransportTest do
  use ExUnit.Case, async: false

  alias AB.HTTP
  alias AB.MCP
  alias AB.MCP.Client.HTTP, as: HTTPClient

  test "Streamable HTTP MCP server enforces Rung 14 token/Host/Origin security and speaks JSON & SSE with AB.MCP.Client.HTTP" do
    {:ok, server} =
      MCP.start_http_server(
        id: :"ab_mcp_http_test_#{System.unique_integer([:positive])}",
        tools: Mix.Tasks.Ab.Mcp.Stdio.default_tools(),
        resources: [
          %{
            uri: "ab://status/version",
            name: "version",
            description: "Server version",
            mime_type: "text/plain",
            reader: fn -> {:ok, "agent_builder 0.1.0"} end
          }
        ]
      )

    on_exit(fn -> _ = MCP.stop_http_server(server) end)

    {:ok, info} = HTTP.server_info(server)
    {:ok, raw_token, _session} = HTTP.issue_token(server)
    url = "http://127.0.0.1:#{info.port}/mcp"

    # 1. Missing token is rejected with 401
    {:ok, unauth_client} = MCP.start_http_client(url: url)
    on_exit(fn -> HTTPClient.close(unauth_client) end)
    assert {:error, {:http_status, 401, _}} = HTTPClient.initialize(unauth_client)

    # 2. Foreign Origin header is rejected with 403
    {:ok, bad_origin_client} =
      MCP.start_http_client(
        url: url,
        token: raw_token,
        headers: [{"origin", "https://evil.example.com"}]
      )

    on_exit(fn -> HTTPClient.close(bad_origin_client) end)
    assert {:error, {:http_status, 403, _}} = HTTPClient.initialize(bad_origin_client)

    # 3. Unsupported MCP-Protocol-Version header is rejected with 400
    {:ok, bad_ver_client} =
      MCP.start_http_client(
        url: url,
        token: raw_token,
        protocol_version: "1999-01-01"
      )

    on_exit(fn -> HTTPClient.close(bad_ver_client) end)
    assert {:error, {:http_status, 400, _}} = HTTPClient.initialize(bad_ver_client)

    # 4. Authenticated client completes full JSON lifecycle on pinned revision 2026-07-28
    {:ok, client} = MCP.start_http_client(url: url, token: raw_token)
    on_exit(fn -> HTTPClient.close(client) end)

    {:ok, init} = HTTPClient.initialize(client)
    assert init["protocolVersion"] == "2026-07-28"
    sid = HTTPClient.session_id(client)
    assert is_binary(sid) and byte_size(sid) > 0

    assert {:ok, %{}} = HTTPClient.ping(client)

    {:ok, tools} = HTTPClient.list_tools(client)
    assert Enum.any?(tools, &(&1["name"] == "ab_add_numbers"))

    {:ok, sum_res} = HTTPClient.call_tool(client, "ab_add_numbers", %{"a" => 19, "b" => 23})
    assert [%{"text" => sum_json}] = sum_res["content"]
    assert JSON.decode!(sum_json) == %{"sum" => 42}

    # Draft 2020-12 schema rejection over HTTP
    assert {:error, {:mcp_error, -32_602, _, _}} =
             HTTPClient.call_tool(client, "ab_add_numbers", %{"a" => "bad"})

    # Resource read over HTTP
    {:ok, res_list} = HTTPClient.list_resources(client)
    assert [%{"uri" => "ab://status/version"}] = res_list
    {:ok, res_read} = HTTPClient.read_resource(client, "ab://status/version")
    assert [%{"text" => "agent_builder 0.1.0"}] = res_read["contents"]

    # 5. Streamable HTTP SSE mode (Accept: text/event-stream) parsed via AB.HTTPC.SSE.Parser
    {:ok, sse_client} =
      MCP.start_http_client(
        url: url,
        token: raw_token,
        accept: "text/event-stream"
      )

    on_exit(fn -> HTTPClient.close(sse_client) end)
    {:ok, sse_init} = HTTPClient.initialize(sse_client)
    assert sse_init["protocolVersion"] == "2026-07-28"

    {:ok, echo_res} = HTTPClient.call_tool(sse_client, "ab_echo", %{"message" => "via SSE"})
    assert [%{"text" => "echo: via SSE"}] = echo_res["content"]

    # 6. Closing client issues DELETE /mcp; reusing deleted session ID returns 404
    assert :ok = HTTPClient.close(client)

    {:ok, stale_resp} =
      AB.HTTPC.request(
        [
          method: :post,
          url: url,
          headers: [
            {"authorization", "Bearer #{raw_token}"},
            {"content-type", "application/json"},
            {"mcp-session-id", sid},
            {"mcp-protocol-version", "2026-07-28"}
          ],
          body: JSON.encode!(%{"jsonrpc" => "2.0", "id" => 99, "method" => "tools/list"})
        ],
        []
      )

    assert stale_resp.status == 404
  end

  test "Streamable HTTP MCP server supports custom OAuth 2.1 :verify callback" do
    {:ok, server} =
      MCP.start_http_server(
        id: :"ab_mcp_oauth_test_#{System.unique_integer([:positive])}",
        tools: Mix.Tasks.Ab.Mcp.Stdio.default_tools(),
        verify: fn
          "oauth2-valid-jwt-token" -> {:ok, %{sub: "user-42", scope: "mcp:tools"}}
          _ -> {:error, :invalid_token}
        end
      )

    on_exit(fn -> _ = MCP.stop_http_server(server) end)

    {:ok, info} = HTTP.server_info(server)
    url = "http://127.0.0.1:#{info.port}/mcp"

    {:ok, bad_client} = MCP.start_http_client(url: url, token: "wrong-token")
    on_exit(fn -> HTTPClient.close(bad_client) end)
    assert {:error, {:http_status, 401, _}} = HTTPClient.initialize(bad_client)

    {:ok, ok_client} = MCP.start_http_client(url: url, token: "oauth2-valid-jwt-token")
    on_exit(fn -> HTTPClient.close(ok_client) end)
    assert {:ok, %{"protocolVersion" => "2026-07-28"}} = HTTPClient.initialize(ok_client)
  end
end
