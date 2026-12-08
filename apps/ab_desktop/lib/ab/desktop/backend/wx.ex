defmodule AB.Desktop.Backend.Wx do
  @moduledoc """
  OTP `:wx` + `:wxWebView` native desktop backend (Rung 27).

  Uses `apply/3` to invoke `:wx` modules dynamically so the app compiles cleanly
  even on minimal Erlang builds where `:wx` is absent, and reports `available?/0`
  accurately at runtime.
  """

  @behaviour AB.Desktop.Backend

  @id_open_repo 1001
  @id_nav_explorer 1002
  @id_nav_viz 1003
  @id_nav_console 1004
  @id_quit 1005

  @impl true
  def available? do
    Code.ensure_loaded?(:wx) and Code.ensure_loaded?(:wxWebView) and
      function_exported?(:wx, :new, 0) and function_exported?(:wxWebView, :new, 2)
  end

  @impl true
  def open(url, opts \\ []) when is_binary(url) do
    if not available?() do
      {:error, :wx_unavailable}
    else
      title = Keyword.get(opts, :title, "Agent Builder — Code Explorer")
      width = Keyword.get(opts, :width, 1280)
      height = Keyword.get(opts, :height, 840)

      try do
        wx = apply(:wx, :new, [])

        frame =
          apply(:wxFrame, :new, [wx, -1, String.to_charlist(title), [size: {width, height}]])

        setup_menu(frame)
        webview = apply(:wxWebView, :new, [frame, -1, [url: String.to_charlist(url)]])
        apply(:wxFrame, :show, [frame])

        {:ok, %{wx: wx, frame: frame, webview: webview, url: url}}
      rescue
        e -> {:error, {:wx_open_failed, Exception.message(e)}}
      catch
        kind, reason -> {:error, {:wx_open_failed, {kind, reason}}}
      end
    end
  end

  @impl true
  def navigate(%{webview: webview}, url) when is_binary(url) do
    try do
      apply(:wxWebView, :loadURL, [webview, String.to_charlist(url)])
      :ok
    rescue
      e -> {:error, {:wx_navigate_failed, Exception.message(e)}}
    catch
      kind, reason -> {:error, {:wx_navigate_failed, {kind, reason}}}
    end
  end

  @impl true
  def close(%{frame: frame}) do
    try do
      apply(:wxFrame, :destroy, [frame])
      :ok
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  def close(_), do: :ok

  @doc "Menu item IDs used by the `:wx` frame menu bar."
  @spec menu_ids() :: map()
  def menu_ids do
    %{
      open_repo: @id_open_repo,
      explorer: @id_nav_explorer,
      visualizations: @id_nav_viz,
      console: @id_nav_console,
      quit: @id_quit
    }
  end

  defp setup_menu(frame) do
    menu_bar = apply(:wxMenuBar, :new, [])
    file_menu = apply(:wxMenu, :new, [])
    apply(:wxMenu, :append, [file_menu, @id_open_repo, ~c"Open Repository...\tCtrl+O"])
    apply(:wxMenu, :append, [file_menu, @id_quit, ~c"Quit\tCtrl+Q"])

    nav_menu = apply(:wxMenu, :new, [])
    apply(:wxMenu, :append, [nav_menu, @id_nav_explorer, ~c"Code Explorer"])
    apply(:wxMenu, :append, [nav_menu, @id_nav_viz, ~c"Visualizations"])
    apply(:wxMenu, :append, [nav_menu, @id_nav_console, ~c"Factory Console"])

    apply(:wxMenuBar, :append, [menu_bar, file_menu, ~c"&File"])
    apply(:wxMenuBar, :append, [menu_bar, nav_menu, ~c"&Navigate"])
    apply(:wxFrame, :setMenuBar, [frame, menu_bar])
    :ok
  end
end
