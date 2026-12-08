defmodule AB.Desktop do
  @moduledoc """
  Public entry point for the Native Desktop Shell (Rung 27).

  Opens the local Code Explorer and Factory Console in an OTP `:wx` + `:wxWebView`
  window when available, or falls back cleanly to the system browser.
  """

  alias AB.Desktop.Backend.Wx
  alias AB.Desktop.Window

  @doc "Starts a supervised desktop window pointing at `url` (defaults to local Explorer)."
  @spec open(keyword()) :: {:ok, pid()} | {:error, term()}
  def open(opts \\ []) when is_list(opts) do
    url = Keyword.get(opts, :url, "http://127.0.0.1:4000/explorer")

    child_spec = %{
      id: Window,
      start: {Window, :start_link, [Keyword.put(opts, :url, url)]},
      restart: :temporary
    }

    DynamicSupervisor.start_child(AB.Desktop.WindowSupervisor, child_spec)
  end

  @doc "Reports whether OTP `:wx` and `:wxWebView` are available in this runtime."
  @spec wx_available?() :: boolean()
  def wx_available?, do: Wx.available?()
end
