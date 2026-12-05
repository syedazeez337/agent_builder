defmodule AB.MCP.StdioTransportTest do
  use ExUnit.Case, async: false

  alias AB.MCP
  alias AB.MCP.Client.Stdio, as: StdioClient
  alias AB.MCP.Server.Stdio, as: StdioServer

  test "AB.MCP.Server.Stdio handles newline-delimited JSON-RPC sessions cleanly" do
    inputs = [
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => "2026-07-28",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "codex", "version" => "1.0"}
        }
      }) <> "\n",
      JSON.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}) <> "\n",
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list", "params" => %{}}) <>
        "\n",
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{"name" => "ab_echo", "arguments" => %{"message" => "hello from codex"}}
      }) <> "\n"
    ]

    {:ok, reader} = Agent.start_link(fn -> inputs end)
    {:ok, writer} = Agent.start_link(fn -> [] end)

    on_exit(fn ->
      if Process.alive?(reader), do: Agent.stop(reader)
      if Process.alive?(writer), do: Agent.stop(writer)
    end)

    :ok =
      StdioServer.run(
        tools: Mix.Tasks.Ab.Mcp.Stdio.default_tools(),
        read_line: fn ->
          Agent.get_and_update(reader, fn
            [head | tail] -> {head, tail}
            [] -> {:eof, []}
          end)
        end,
        write_line: fn line ->
          Agent.update(writer, &(&1 ++ [line]))
        end
      )

    outputs = Agent.get(writer, & &1) |> Enum.map(&JSON.decode!/1)
    assert length(outputs) == 3

    [init_resp, list_resp, call_resp] = outputs
    assert init_resp["result"]["protocolVersion"] == "2026-07-28"
    assert Enum.any?(list_resp["result"]["tools"], &(&1["name"] == "ab_echo"))
    assert [%{"text" => "echo: hello from codex"}] = call_resp["result"]["content"]
  end

  test "AB.MCP.Client.Stdio communicates with an external subprocess MCP server via AB.Process" do
    # Write a standalone external MCP server script (run by `elixir` with no umbrella code)
    # that also emits diagnostic stderr chatter to verify stream resilience.
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "ab_mcp_ext_server_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    script_path = Path.join(tmp_dir, "third_party_mcp_server.exs")

    File.write!(script_path, ~S"""
    IO.puts(:stderr, "[third-party-mcp] starting up")

    defmodule ExternalServer do
      def loop do
        case IO.read(:stdio, :line) do
          :eof -> :ok
          {:error, _} -> :ok
          line ->
            trimmed = String.trim(line)
            if trimmed != "" do
              msg = JSON.decode!(trimmed)
              handle(msg)
            end
            loop()
        end
      end

      defp handle(%{"id" => id, "method" => "initialize", "params" => params}) do
        reply(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "protocolVersion" => Map.get(params, "protocolVersion", "2026-07-28"),
            "capabilities" => %{"tools" => %{}},
            "serverInfo" => %{"name" => "external-fixture-server", "version" => "0.9.0"}
          }
        })
      end

      defp handle(%{"method" => "notifications/initialized"}), do: :ok

      defp handle(%{"id" => id, "method" => "ping"}) do
        reply(%{"jsonrpc" => "2.0", "id" => id, "result" => %{}})
      end

      defp handle(%{"id" => id, "method" => "tools/list"}) do
        reply(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "tools" => [
              %{
                "name" => "reverse_text",
                "description" => "Reverses input text",
                "inputSchema" => %{
                  "type" => "object",
                  "properties" => %{"text" => %{"type" => "string"}},
                  "required" => ["text"]
                }
              }
            ]
          }
        })
      end

      defp handle(%{"id" => id, "method" => "tools/call", "params" => %{"name" => "reverse_text", "arguments" => %{"text" => text}}}) do
        reply(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "result" => %{
            "content" => [%{"type" => "text", "text" => String.reverse(text)}],
            "isError" => false
          }
        })
      end

      defp handle(%{"id" => id, "method" => method}) do
        reply(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "error" => %{"code" => -32601, "message" => "Unknown method: #{method}"}
        })
      end

      defp reply(map) do
        IO.binwrite(:stdio, JSON.encode!(map) <> "\n")
      end
    end

    ExternalServer.loop()
    """)

    {:ok, client} =
      MCP.start_stdio_client(
        command: "elixir",
        args: ["third_party_mcp_server.exs"],
        cwd: tmp_dir
      )

    on_exit(fn -> StdioClient.close(client) end)

    {:ok, init} = StdioClient.initialize(client, timeout: 30_000)
    assert init["protocolVersion"] == "2026-07-28"
    assert init["serverInfo"]["name"] == "external-fixture-server"

    assert {:ok, %{}} = StdioClient.ping(client)

    {:ok, tools} = StdioClient.list_tools(client)
    assert [%{"name" => "reverse_text"}] = tools

    {:ok, result} = StdioClient.call_tool(client, "reverse_text", %{"text" => "agent_builder"})
    assert [%{"type" => "text", "text" => "redliub_tnega"}] = result["content"]
    assert result["isError"] == false

    assert :ok = StdioClient.close(client)
  end

  test "AB.MCP.Client.Stdio interoperates end-to-end with a Python third-party MCP server" do
    python_bin = find_real_python()

    if is_binary(python_bin) do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "ab_mcp_py_server_#{System.unique_integer([:positive, :monotonic])}"
        )

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      py_script = Path.join(tmp_dir, "mcp_server.py")

      File.write!(py_script, ~S"""
      import json, sys

      print("python-mcp-server ready", file=sys.stderr, flush=True)

      while True:
          raw = sys.stdin.readline()
          if not raw:
              break
          line = raw.strip()
          if not line:
              continue
          msg = json.loads(line)
          method = msg.get("method")
          req_id = msg.get("id")
          if method == "initialize":
              resp = {
                  "jsonrpc": "2.0",
                  "id": req_id,
                  "result": {
                      "protocolVersion": msg.get("params", {}).get("protocolVersion", "2026-07-28"),
                      "capabilities": {"tools": {}},
                      "serverInfo": {"name": "python-third-party-mcp", "version": "1.0.0"},
                  },
              }
              print(json.dumps(resp), flush=True)
          elif method == "notifications/initialized":
              continue
          elif method == "tools/list":
              resp = {
                  "jsonrpc": "2.0",
                  "id": req_id,
                  "result": {
                      "tools": [
                          {
                              "name": "uppercase",
                              "description": "Uppercases a string",
                              "inputSchema": {
                                  "type": "object",
                                  "properties": {"value": {"type": "string"}},
                                  "required": ["value"],
                              },
                          }
                      ]
                  },
              }
              print(json.dumps(resp), flush=True)
          elif method == "tools/call":
              args = msg.get("params", {}).get("arguments", {})
              resp = {
                  "jsonrpc": "2.0",
                  "id": req_id,
                  "result": {
                      "content": [{"type": "text", "text": args["value"].upper()}],
                      "isError": False,
                  },
              }
              print(json.dumps(resp), flush=True)
      """)

      {:ok, client} =
        MCP.start_stdio_client(
          command: python_bin,
          args: ["-u", "mcp_server.py"],
          cwd: tmp_dir
        )

      on_exit(fn -> StdioClient.close(client) end)

      {:ok, init} = StdioClient.initialize(client, timeout: 30_000)
      assert init["protocolVersion"] == "2026-07-28"
      assert init["serverInfo"]["name"] == "python-third-party-mcp"

      {:ok, tools} = StdioClient.list_tools(client)
      assert [%{"name" => "uppercase"}] = tools

      {:ok, call_res} = StdioClient.call_tool(client, "uppercase", %{"value" => "milestone 2"})
      assert [%{"type" => "text", "text" => "MILESTONE 2"}] = call_res["content"]

      assert :ok = StdioClient.close(client)
    end
  end

  defp find_real_python do
    candidates =
      if AB.Platform.os_family() == :windows,
        do: ["python", "python3"],
        else: ["python3", "python"]

    Enum.find_value(candidates, fn name ->
      case System.find_executable(name) do
        path when is_binary(path) ->
          if String.contains?(String.downcase(path), "windowsapps"), do: nil, else: path

        nil ->
          nil
      end
    end)
  end
end
