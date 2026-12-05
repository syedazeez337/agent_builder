defmodule AB.MCP.ProtocolAndHandlerTest do
  use ExUnit.Case, async: true

  alias AB.MCP
  alias AB.MCP.Protocol
  alias AB.MCP.Server.Handler

  test "pins protocol revision 2026-07-28 and negotiates supported revisions" do
    assert MCP.protocol_version() == "2026-07-28"
    assert Protocol.negotiate_version("2026-07-28") == "2026-07-28"
    assert Protocol.negotiate_version("2025-11-25") == "2025-11-25"
    assert Protocol.negotiate_version("2025-06-18") == "2025-06-18"
    assert Protocol.negotiate_version("2024-11-05") == "2024-11-05"
    assert Protocol.negotiate_version("1999-01-01") == "2026-07-28"
    assert Protocol.negotiate_version(nil) == "2026-07-28"
  end

  test "handler enforces initialization, Draft 2020-12 schema validation, redaction, resources, and prompts" do
    handler =
      Handler.new!(
        instructions: "Test server",
        tools: [
          %{
            name: "multiply",
            description: "Multiplies two integers",
            input_schema: %{
              "type" => "object",
              "properties" => %{
                "a" => %{"type" => "integer"},
                "b" => %{"type" => "integer"}
              },
              "required" => ["a", "b"],
              "additionalProperties" => false
            },
            handler: fn %{"a" => a, "b" => b} -> {:ok, %{"product" => a * b}} end
          },
          %{
            name: "leaky_tool",
            description: "Returns a string containing a secret token",
            input_schema: %{"type" => "object", "properties" => %{}},
            handler: fn _ -> {:ok, "token=ghp_1234567890abcdefghijklmnop"} end
          },
          %{
            name: "crashing_tool",
            description: "Raises an error",
            input_schema: %{"type" => "object", "properties" => %{}},
            handler: fn _ -> raise "boom" end
          }
        ],
        resources: [
          %{
            uri: "ab://docs/readme",
            name: "readme",
            description: "Project summary",
            mime_type: "text/plain",
            reader: fn -> {:ok, "Agent Builder secret sk-ant-abcdefghijklmnopqrstuvwx"} end
          }
        ],
        prompts: [
          %{
            name: "review",
            description: "Code review prompt",
            arguments: [%{"name" => "target", "required" => true}],
            renderer: fn args ->
              {:ok,
               [
                 %{
                   "role" => "user",
                   "content" => %{"type" => "text", "text" => "Review #{args["target"]}"}
                 }
               ]}
            end
          }
        ]
      )

    # Calling tools/list before initialize is rejected
    {pre_err, handler} = Handler.handle_message(handler, Protocol.request(1, "tools/list", %{}))
    assert pre_err["error"]["code"] == Protocol.invalid_request_code()

    # Initialize
    {init_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(2, "initialize", %{
          "protocolVersion" => "2026-07-28",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test-client", "version" => "1.0"}
        })
      )

    assert init_resp["result"]["protocolVersion"] == "2026-07-28"
    assert init_resp["result"]["capabilities"]["tools"] == %{"listChanged" => false}
    assert init_resp["result"]["capabilities"]["resources"] == %{"listChanged" => false}
    assert init_resp["result"]["capabilities"]["prompts"] == %{"listChanged" => false}

    # Notification produces no response
    {notif_resp, handler} =
      Handler.handle_message(handler, Protocol.notification("notifications/initialized"))

    assert notif_resp == nil

    # Valid tool call
    {call_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(3, "tools/call", %{
          "name" => "multiply",
          "arguments" => %{"a" => 6, "b" => 7}
        })
      )

    assert call_resp["result"]["isError"] == false
    assert [%{"type" => "text", "text" => text}] = call_resp["result"]["content"]
    assert JSON.decode!(text) == %{"product" => 42}

    # Schema violation (wrong type / extra field) -> -32602
    {bad_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(4, "tools/call", %{
          "name" => "multiply",
          "arguments" => %{"a" => "not-an-int", "b" => 7}
        })
      )

    assert bad_resp["error"]["code"] == Protocol.invalid_params_code()

    # Secret redaction in tool output
    {redacted_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(5, "tools/call", %{"name" => "leaky_tool", "arguments" => %{}})
      )

    assert [%{"text" => safe_text}] = redacted_resp["result"]["content"]
    refute safe_text =~ "ghp_"
    assert safe_text =~ "[REDACTED]"

    # Crashing tool returns structured MCP isError instead of crashing
    {crash_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(6, "tools/call", %{"name" => "crashing_tool", "arguments" => %{}})
      )

    assert crash_resp["result"]["isError"] == true
    assert [%{"text" => crash_text}] = crash_resp["result"]["content"]
    assert crash_text =~ "boom"

    # Resources & Prompts
    {res_resp, handler} =
      Handler.handle_message(
        handler,
        Protocol.request(7, "resources/read", %{"uri" => "ab://docs/readme"})
      )

    assert [%{"text" => res_text}] = res_resp["result"]["contents"]
    refute res_text =~ "sk-ant-"
    assert res_text =~ "[REDACTED]"

    {prompt_resp, _handler} =
      Handler.handle_message(
        handler,
        Protocol.request(8, "prompts/get", %{
          "name" => "review",
          "arguments" => %{"target" => "ab_mcp"}
        })
      )

    assert [%{"content" => %{"text" => "Review ab_mcp"}}] = prompt_resp["result"]["messages"]
  end
end
