defmodule AB.LSPTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Index
  alias AB.LSP.{Client, Framing, IndexBridge}

  defmodule FakeLSPServer do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, %{client: nil, buf: "", delay_ms: Keyword.get(opts, :delay_ms, 0)}}

    @impl true
    def handle_info({:lsp_attach, pid}, state), do: {:noreply, %{state | client: pid}}

    def handle_info({:lsp_send, frame}, state) do
      {:ok, msgs, rest} = Framing.decode(state.buf <> frame)

      Enum.each(msgs, fn msg ->
        if state.delay_ms > 0 do
          Process.send_after(self(), {:reply_msg, msg}, state.delay_ms)
        else
          send_reply(state.client, msg)
        end
      end)

      {:noreply, %{state | buf: rest}}
    end

    def handle_info({:reply_msg, msg}, state) do
      send_reply(state.client, msg)
      {:noreply, state}
    end

    defp send_reply(nil, _msg), do: :ok

    defp send_reply(client, %{"id" => id, "method" => "initialize"}) do
      reply(client, %{"jsonrpc" => "2.0", "id" => id, "result" => %{"capabilities" => %{}}})
    end

    defp send_reply(client, %{"id" => id, "method" => "textDocument/documentSymbol"}) do
      symbols = [
        %{
          "name" => "compute",
          "kind" => 12,
          "detail" => "def compute(x: int) -> int",
          "range" => %{"start" => %{"line" => 0}, "end" => %{"line" => 3}}
        }
      ]

      reply(client, %{"jsonrpc" => "2.0", "id" => id, "result" => symbols})
    end

    defp send_reply(client, %{"id" => id, "method" => "textDocument/definition"}) do
      reply(client, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "result" => [%{"uri" => "file:///app/math.py", "range" => %{"start" => %{"line" => 0}}}]
      })
    end

    defp send_reply(client, %{"id" => id, "method" => "callHierarchy/outgoingCalls"}) do
      reply(client, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "result" => [%{"to" => %{"name" => "helper", "uri" => "file:///app/util.py"}}]
      })
    end

    defp send_reply(client, %{"id" => id, "method" => "shutdown"}) do
      reply(client, %{"jsonrpc" => "2.0", "id" => id, "result" => nil})
    end

    defp send_reply(_client, _other), do: :ok

    defp reply(client, msg) do
      {:ok, frame} = Framing.encode(msg)
      # Split into two chunks to verify streaming reassembly
      half = div(byte_size(frame), 2)
      send(client, {:lsp_data, binary_part(frame, 0, half)})
      send(client, {:lsp_data, binary_part(frame, half, byte_size(frame) - half)})
    end
  end

  test "LSP client handles initialize, symbols, definition, call hierarchy, and index merge" do
    server = start_supervised!({FakeLSPServer, []})

    client =
      start_supervised!(
        {Client,
         server_name: "pyright", transport_pid: server, id: "test-lsp-#{System.unique_integer()}"}
      )

    assert {:ok, %{"capabilities" => %{}}} = Client.initialize(client, "file:///workspace")
    assert {:ok, symbols} = Client.document_symbols(client, "file:///workspace/app/math.py")

    assert {:ok, [%{"uri" => "file:///app/math.py"}]} =
             Client.definition(client, "file:///workspace/app/math.py", 0, 4)

    assert {:ok, outgoing} = Client.outgoing_calls(client, %{"name" => "compute"})

    comps = IndexBridge.symbols_to_components("pyright", "app/math.py", symbols)
    assert [%{id: "pyright:app.math.compute", source: {:lsp, "pyright"}}] = comps

    edges = IndexBridge.outgoing_to_edges("pyright", "pyright:app.math.compute", outgoing)

    assert [
             %{
               from: "pyright:app.math.compute",
               to: "pyright:util.helper",
               confidence: :high,
               source: {:lsp, "pyright"}
             }
           ] = edges

    # Merge into a real AB.Index
    tmp = Path.join(System.tmp_dir!(), "ab_lsp_idx_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, idx} = Index.build(tmp)
    {:ok, merged} = Index.merge_external(idx, comps, edges)
    on_exit(fn -> Index.close(merged) end)

    assert {:ok, %{source: {:lsp, "pyright"}}} =
             Index.get_component(merged, "pyright:app.math.compute")

    assert :ok = Client.shutdown(client)
  end

  test "W3 & W9: explicit request timeout and oversized frame rejection" do
    slow_server = start_supervised!({FakeLSPServer, delay_ms: 500})
    client = start_supervised!({Client, server_name: "slow", transport_pid: slow_server})

    assert {:error, :timeout} = Client.request(client, "initialize", %{}, 50)

    assert {:error, :frame_too_large} =
             Framing.decode("Content-Length: 99999999\r\n\r\n{}", max_frame_bytes: 1024)

    assert {:error, :missing_content_length} = Framing.decode("X-Other: 1\r\n\r\n{}")
  end

  property "Framing.encode/1 and decode/1 round-trip arbitrary JSON-RPC payloads across arbitrary chunk splits" do
    check all(
            id <- StreamData.integer(1..10_000),
            method <- StreamData.string(:alphanumeric, min_length: 1, max_length: 20),
            split_at <- StreamData.integer(0..60)
          ) do
      msg = %{"jsonrpc" => "2.0", "id" => id, "method" => method}
      {:ok, frame} = Framing.encode(msg)
      cut = min(split_at, byte_size(frame))
      part1 = binary_part(frame, 0, cut)
      part2 = binary_part(frame, cut, byte_size(frame) - cut)

      {:ok, msgs1, rem1} = Framing.decode(part1)
      {:ok, msgs2, rem2} = Framing.decode(rem1 <> part2)
      assert msgs1 ++ msgs2 == [msg]
      assert rem2 == ""
    end
  end
end
