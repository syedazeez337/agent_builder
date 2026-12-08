defmodule AB.MCP.ExplorerToolsTest do
  use ExUnit.Case, async: true

  alias AB.Index
  alias AB.Index.MCP, as: ExplorerMCP
  alias AB.MCP.Server.Handler

  test "serves AB.Index code explorer queries over MCP with schema validation" do
    tmp = Path.join(System.tmp_dir!(), "ab_mcp_exp_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "lib"))

    File.write!(Path.join(tmp, "lib/calc.ex"), """
    defmodule Calc do
      @doc "Adds two numbers."
      def add(a, b), do: a + b
      def double(x), do: add(x, x)
    end
    """)

    {:ok, idx} = Index.build(tmp, respect_gitignore: false)

    on_exit(fn ->
      Index.close(idx)
      File.rm_rf(tmp)
    end)

    handler = Handler.new!(tools: ExplorerMCP.tools(idx))

    {init_resp, handler} =
      Handler.handle_message(handler, %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2026-07-28", "clientInfo" => %{"name" => "test"}}
      })

    assert init_resp["result"]["capabilities"]["tools"]

    {list_resp, handler} =
      Handler.handle_message(handler, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"})

    names = Enum.map(list_resp["result"]["tools"], & &1["name"])
    assert "explorer_search" in names
    assert "explorer_component" in names
    assert "explorer_impact" in names
    assert "explorer_examples" in names

    # Register the same fixture in Hoard and verify explorer_examples via MCP
    {:ok, _} = AB.Index.Hoard.register("mcp-demo", tmp, tags: ["math"], respect_gitignore: false)
    on_exit(fn -> AB.Index.Hoard.unregister("mcp-demo") end)

    {hoard_resp, handler} =
      Handler.handle_message(handler, %{
        "jsonrpc" => "2.0",
        "id" => 20,
        "method" => "tools/call",
        "params" => %{
          "name" => "explorer_examples",
          "arguments" => %{"query" => "Adds two numbers", "tag" => "math"}
        }
      })

    [%{"text" => hoard_json}] = hoard_resp["result"]["content"]
    assert JSON.decode!(hoard_json)["examples"] |> Enum.any?(&(&1["repo"] == "mcp-demo"))

    {search_resp, handler} =
      Handler.handle_message(handler, %{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{
          "name" => "explorer_search",
          "arguments" => %{"query" => "Adds two numbers"}
        }
      })

    [%{"text" => json_text}] = search_resp["result"]["content"]
    assert JSON.decode!(json_text)["results"] |> Enum.any?(&(&1["id"] == "Calc.add/2"))

    {impact_resp, _handler} =
      Handler.handle_message(handler, %{
        "jsonrpc" => "2.0",
        "id" => 4,
        "method" => "tools/call",
        "params" => %{"name" => "explorer_impact", "arguments" => %{"symbol" => "Calc.add/2"}}
      })

    [%{"text" => impact_text}] = impact_resp["result"]["content"]
    assert JSON.decode!(impact_text)["impact"] == ["Calc.double/1"]
  end
end
