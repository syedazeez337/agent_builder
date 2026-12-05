defmodule AB.Web.GalleryLiveTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias AB.HTTP
  alias AB.Web
  alias AB.Web.GalleryLive
  alias AB.Web.LiveHarness

  test "serves /gallery SSR HTML and prebuilt vendor JS/CSS assets with zero bundler" do
    conn = conn(:get, "/gallery") |> AB.Web.Endpoint.call([])
    assert conn.status == 200
    assert conn.resp_body =~ "UI Shell &amp; Component Kit Gallery"
    assert conn.resp_body =~ "/assets/vendor/phoenix/phoenix.min.js"
    assert conn.resp_body =~ "/assets/vendor/live_view/phoenix_live_view.min.js"
    assert conn.resp_body =~ "/assets/js/app.js"
    assert conn.resp_body =~ "/assets/css/tokens.css"

    for asset <- [
          "/assets/vendor/phoenix/phoenix.min.js",
          "/assets/vendor/live_view/phoenix_live_view.min.js",
          "/assets/css/tokens.css",
          "/assets/css/base.css",
          "/assets/css/components.css",
          "/assets/js/app.js",
          "/assets/js/hooks.js"
        ] do
      asset_conn = conn(:get, asset) |> AB.Web.Endpoint.call([])
      assert asset_conn.status == 200, "expected 200 for #{asset}, got #{asset_conn.status}"
      assert byte_size(asset_conn.resp_body) > 100
    end
  end

  test "gallery renders every component, supports keyboard navigation, themes, and passes accessibility checks" do
    view = LiveHarness.mount(GalleryLive)
    doc = LiveHarness.parse(view)

    # All components rendered
    assert Floki.find(doc, "#gallery-tabs [role='tab']") |> length() == 3
    assert Floki.find(doc, "#gallery-tree [role='treeitem']") != []
    assert Floki.find(doc, "#gallery-table tbody tr") |> length() == 4
    assert Floki.find(doc, "#gallery-split-handle[role='separator']") != []
    assert Floki.find(doc, "#gallery-vlist [role='listitem']") |> length() == 20
    assert Floki.find(doc, "#gallery-code-pre") != []
    assert Floki.find(doc, "#ab-toast-region [role='status']") != []

    # Accessibility check in light theme
    LiveHarness.assert_accessible!(view)

    # Toggle dark theme
    view = LiveHarness.event(view, "toggle_theme")
    assert Floki.find(LiveHarness.parse(view), "#ab-app-shell[data-theme='dark']") != []
    LiveHarness.assert_accessible!(view)

    # Command palette keyboard open, filter, navigate, and execute
    view = LiveHarness.event(view, "toggle_palette")

    assert Floki.find(
             LiveHarness.parse(view),
             "#command-palette[role='dialog'][aria-modal='true']"
           ) != []

    LiveHarness.assert_accessible!(view)

    view = LiveHarness.event(view, "filter_palette", %{"query" => "Toast"})

    assert Floki.find(LiveHarness.parse(view), "#command-palette-list [role='option']")
           |> length() == 1

    view = LiveHarness.event(view, "execute_active_command")
    assert Floki.find(LiveHarness.parse(view), "#command-palette") == []
    assert LiveHarness.html(view) =~ "Command executed from command palette."

    # Keyboard tab switching (ArrowRight / ArrowLeft)
    view =
      LiveHarness.event(view, "tab_keydown", %{"key" => "ArrowRight", "current" => "overview"})

    assert Floki.find(LiveHarness.parse(view), "#gallery-tabs-tab-keyboard[aria-selected='true']") !=
             []

    view =
      LiveHarness.event(view, "tab_keydown", %{"key" => "ArrowLeft", "current" => "keyboard"})

    assert Floki.find(LiveHarness.parse(view), "#gallery-tabs-tab-overview[aria-selected='true']") !=
             []

    # Split pane keyboard resize with clamping
    view = LiveHarness.event(view, "resize_split", %{"delta" => 15})

    assert Floki.attribute(
             Floki.find(LiveHarness.parse(view), "#gallery-split-handle"),
             "aria-valuenow"
           ) == ["55"]

    # Virtualized 10,000-item list stays windowed to 20 DOM rows when scrolling
    view = LiveHarness.event(view, "virtual_scroll", %{"offset" => 500})
    vdoc = LiveHarness.parse(view)
    rows = Floki.find(vdoc, "#gallery-vlist [role='listitem']")
    assert length(rows) == 20
    assert Floki.attribute(hd(rows), "aria-posinset") == ["501"]
    assert Floki.attribute(hd(rows), "aria-setsize") == ["10000"]

    # Sortable table & tree collapse/expand
    view = LiveHarness.event(view, "sort_table", %{"column" => "name"})
    assert Floki.find(LiveHarness.parse(view), "#gallery-table th[aria-sort='descending']") != []

    view = LiveHarness.event(view, "toggle_tree_node", %{"id" => "ab_web"})
    assert Floki.find(LiveHarness.parse(view), "#gallery-tree [aria-expanded='false']") != []
  end

  test "AB.Web.start_server guards LiveView UI behind Rung 14 Host check and session token" do
    {:ok, server} = Web.start_server(id: :"ab_web_test_#{System.unique_integer([:positive])}")
    on_exit(fn -> _ = Web.stop_server(server) end)

    {:ok, info} = HTTP.server_info(server)
    {:ok, raw_token, _session} = HTTP.issue_token(server)

    # 1. Missing token is refused with 401
    {:ok, unauth_status, _body} = raw_get(info.port, "127.0.0.1:#{info.port}", "/gallery", nil)
    assert unauth_status == 401

    # 2. Foreign Host header is refused against DNS rebinding
    {:ok, foreign_status, _body} =
      raw_get(info.port, "evil.example.com:#{info.port}", "/gallery", raw_token)

    assert foreign_status in [400, 403]

    # 3. Valid loopback Host + per-session token serves /gallery
    {:ok, ok_status, body} = raw_get(info.port, "127.0.0.1:#{info.port}", "/gallery", raw_token)
    assert ok_status == 200
    assert body =~ "UI Shell &amp; Component Kit Gallery"

    # 4. LiveView WebSocket upgrade over loopback with cookie token succeeds (101)
    {:ok, ws_status, ws_resp} =
      raw_ws_upgrade(
        info.port,
        "127.0.0.1:#{info.port}",
        "http://127.0.0.1:#{info.port}",
        raw_token
      )

    assert ws_status == 101
    assert String.downcase(ws_resp) =~ "upgrade: websocket"

    # 5. LiveView WebSocket upgrade with foreign Origin is rejected (403)
    {:ok, bad_origin_status, _} =
      raw_ws_upgrade(
        info.port,
        "127.0.0.1:#{info.port}",
        "https://evil.example.com",
        raw_token
      )

    assert bad_origin_status == 403

    # 6. /_auth exchanges a valid session token for an HttpOnly SameSite=Strict cookie
    {:ok, bad_auth_status, _} =
      raw_get(info.port, "127.0.0.1:#{info.port}", "/_auth?token=wrong", nil)

    assert bad_auth_status == 401

    {:ok, auth_status, auth_resp} =
      raw_get(
        info.port,
        "127.0.0.1:#{info.port}",
        "/_auth?token=#{raw_token}&next=/gallery",
        nil
      )

    assert auth_status == 302
    assert auth_resp =~ "_ab_http_token=#{raw_token}"
    assert String.downcase(auth_resp) =~ "httponly"
    assert String.downcase(auth_resp) =~ "samesite=strict"
    assert String.downcase(auth_resp) =~ "location: /gallery"

    # Open redirect attempt is sanitized back to /console
    {:ok, safe_redir_status, safe_redir_resp} =
      raw_get(
        info.port,
        "127.0.0.1:#{info.port}",
        "/_auth?token=#{raw_token}&next=//evil.example.com",
        nil
      )

    assert safe_redir_status == 302
    assert String.downcase(safe_redir_resp) =~ "location: /console"
  end

  defp raw_ws_upgrade(port, host_header, origin, token) do
    ws_key = Base.encode64(:crypto.strong_rand_bytes(16))

    req =
      "GET /live/websocket?vsn=2.0.0 HTTP/1.1\r\n" <>
        "Host: #{host_header}\r\n" <>
        "Origin: #{origin}\r\n" <>
        "Cookie: _ab_http_token=#{token}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{ws_key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n\r\n"

    with {:ok, sock} <- :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000),
         :ok <- :gen_tcp.send(sock, req),
         {:ok, resp} <- recv_headers(sock, "") do
      :gen_tcp.close(sock)
      [status_line | _] = String.split(resp, "\r\n", parts: 2)
      [_, code_str | _] = String.split(status_line, " ")
      {:ok, String.to_integer(code_str), resp}
    end
  end

  defp recv_headers(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, chunk} -> recv_headers(sock, acc <> chunk)
        {:error, :closed} -> {:ok, acc}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp raw_get(port, host_header, path, token) do
    auth_line = if token, do: "Authorization: Bearer #{token}\r\n", else: ""

    req =
      "GET #{path} HTTP/1.1\r\n" <>
        "Host: #{host_header}\r\n" <>
        auth_line <>
        "Connection: close\r\n\r\n"

    with {:ok, sock} <- :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000),
         :ok <- :gen_tcp.send(sock, req),
         {:ok, resp} <- recv_all(sock, "") do
      :gen_tcp.close(sock)
      [status_line | _] = String.split(resp, "\r\n", parts: 2)
      [_, code_str | _] = String.split(status_line, " ")
      {:ok, String.to_integer(code_str), resp}
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> {:ok, acc}
      {:error, reason} -> {:error, reason}
    end
  end
end
