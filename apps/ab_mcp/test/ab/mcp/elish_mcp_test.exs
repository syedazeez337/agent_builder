defmodule AB.MCP.ElishTest do
  use ExUnit.Case, async: false

  alias AB.MCP.Elish
  alias AB.MCP.Elish.Fetch
  alias AB.MCP.Protocol
  alias AB.MCP.Server.Handler

  defmodule MockHTTPC do
    def request(req, _opts) when is_list(req) do
      if Keyword.get(req, :url) == "https://example.test/docs" do
        html = """
        <!DOCTYPE html>
        <html>
          <head><style>body { color: red; }</style></head>
          <body>
            <nav>Home | Docs</nav>
            <h1>Rust Sync Primitives</h1>
            <h2>OnceLock</h2>
            <p>A synchronization primitive which can nominally be written to only once.</p>
            <h2>Mutex</h2>
            <p>A mutual exclusion primitive useful for protecting shared data.</p>
            <footer>Copyright</footer>
          </body>
        </html>
        """

        {:ok, %{status: 200, headers: [{"content-type", "text/html"}], body: html}}
      else
        {:error, :not_found}
      end
    end
  end

  describe "AB.MCP.Elish 3-tool MCP interface" do
    @tag :tmp_dir
    test "exposes run, run_batch, and session over MCP Handler", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "sample.txt"), "line1\nneedle here\nline3\n")

      handler =
        Handler.new!(
          server_info: %{"name" => "elish", "version" => "0.1.0"},
          tools: Elish.tools(root: dir, fetch_opts: [httpc: MockHTTPC])
        )

      # initialize
      {init_resp, handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{
            "protocolVersion" => Protocol.protocol_version(),
            "capabilities" => %{},
            "clientInfo" => %{"name" => "test", "version" => "1.0"}
          }
        })

      assert init_resp["result"]["serverInfo"]["name"] == "elish"

      {_, handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "method" => "notifications/initialized"
        })

      # tools/list
      {list_resp, handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/list",
          "params" => %{}
        })

      names = Enum.map(list_resp["result"]["tools"], & &1["name"])
      assert names == ["run", "run_batch", "session"]

      # tools/call run (rg + fetch)
      {run_resp, handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "tools/call",
          "params" => %{"name" => "run", "arguments" => %{"cmd" => "rg needle ."}}
        })

      refute run_resp["result"]["isError"]
      [%{"text" => text}] = run_resp["result"]["content"]
      assert text =~ "needle here"

      # tools/call run_batch
      {batch_resp, handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{
            "name" => "run_batch",
            "arguments" => %{
              "cmds" => ["wc -l sample.txt", "fetch https://example.test/docs --section OnceLock"]
            }
          }
        })

      refute batch_resp["result"]["isError"]
      [%{"text" => batch_text}] = batch_resp["result"]["content"]
      assert batch_text =~ "OnceLock"
      assert batch_text =~ "written to only once"

      # tools/call session list
      {sess_resp, _handler} =
        Handler.handle_message(handler, %{
          "jsonrpc" => "2.0",
          "id" => 5,
          "method" => "tools/call",
          "params" => %{"name" => "session", "arguments" => %{"action" => "list"}}
        })

      refute sess_resp["result"]["isError"]
    end
  end

  describe "AB.MCP.Elish.Fetch HTML distiller" do
    test "strips boilerplate and supports --section, --find, and --lines" do
      assert {:ok, sec} =
               Fetch.run(["https://example.test/docs", "--section", "Mutex"], httpc: MockHTTPC)

      assert sec =~ "## Mutex"
      assert sec =~ "mutual exclusion"
      refute sec =~ "Copyright"
      refute sec =~ "OnceLock"

      assert {:ok, found} =
               Fetch.run(["https://example.test/docs", "--find", "nominally"], httpc: MockHTTPC)

      assert found =~ "written to only once"
    end
  end
end
