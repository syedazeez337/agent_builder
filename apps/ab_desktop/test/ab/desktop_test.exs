defmodule AB.DesktopTest do
  use ExUnit.Case, async: true

  alias AB.Desktop
  alias AB.Desktop.Backend.Browser
  alias AB.Desktop.Window

  defmodule FakeWxAvailable do
    @behaviour AB.Desktop.Backend
    @impl true
    def available?, do: true
    @impl true
    def open(url, _opts), do: {:ok, %{opened: url}}
    @impl true
    def navigate(_h, _url), do: :ok
    @impl true
    def close(_h), do: :ok
  end

  defmodule FakeWxUnavailable do
    @behaviour AB.Desktop.Backend
    @impl true
    def available?, do: false
    @impl true
    def open(_url, _opts), do: {:error, :wx_unavailable}
    @impl true
    def navigate(_h, _url), do: {:error, :wx_unavailable}
    @impl true
    def close(_h), do: :ok
  end

  test "opens native :wx backend when available and supports navigation" do
    {:ok, pid} =
      Desktop.open(
        url: "http://127.0.0.1:4000/explorer",
        wx_backend: FakeWxAvailable
      )

    assert {:ok, %{mode: :wx, url: "http://127.0.0.1:4000/explorer"}} = Window.status(pid)
    assert :ok = Window.navigate(pid, "http://127.0.0.1:4000/explorer/visualizations")
    assert {:ok, %{url: "http://127.0.0.1:4000/explorer/visualizations"}} = Window.status(pid)
    assert :ok = Window.close(pid)
  end

  test "falls back cleanly to system browser when :wx is unavailable" do
    {:ok, pid} =
      Desktop.open(
        url: "http://127.0.0.1:4000/explorer",
        wx_backend: FakeWxUnavailable,
        backend_opts: [launcher: fn _url -> :ok end]
      )

    assert {:ok, %{mode: :browser, url: "http://127.0.0.1:4000/explorer"}} = Window.status(pid)
    assert :ok = Window.close(pid)
  end

  test "W1: crashing the desktop window leaves the web server and explorer workspace running" do
    ws_pid_before = Process.whereis(AB.Web.Explorer.Workspace)
    assert is_pid(ws_pid_before)

    {:ok, win_pid} =
      Desktop.open(
        url: "http://127.0.0.1:4000/explorer",
        wx_backend: FakeWxAvailable
      )

    ref = Process.monitor(win_pid)
    Process.exit(win_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^win_pid, :killed}, 2_000

    assert Process.whereis(AB.Web.Explorer.Workspace) == ws_pid_before
    assert Process.alive?(ws_pid_before)
  end

  test "Browser backend rejects non-loopback URLs and builds OS-specific commands" do
    assert {:error, :invalid_url} = Browser.open("https://evil.example.com/phish")
    assert {"rundll32", _} = Browser.browser_command(:windows, "http://127.0.0.1:4000/explorer")
    assert {"open", _} = Browser.browser_command(:macos, "http://127.0.0.1:4000/explorer")
    assert {"xdg-open", _} = Browser.browser_command(:linux, "http://127.0.0.1:4000/explorer")
  end
end
