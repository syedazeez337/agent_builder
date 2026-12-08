defmodule AB.Desktop.Window do
  @moduledoc """
  Supervised desktop window process (Rung 27).

  Tries the native `:wx` + `:wxWebView` backend first and falls back cleanly
  to the system browser backend when `:wx` is unavailable or fails to open.
  Isolated under `AB.Desktop.WindowSupervisor` so a crash never affects the
  local web server (W1).
  """

  use GenServer

  alias AB.Desktop.Backend.{Browser, Wx}

  @call_timeout 10_000

  @doc "Starts a desktop window process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Returns the current window status (`%{mode: :wx | :browser, url: ...}`)."
  @spec status(pid()) :: {:ok, map()}
  def status(pid) when is_pid(pid) do
    GenServer.call(pid, :status, @call_timeout)
  end

  @doc "Navigates the window to `url`."
  @spec navigate(pid(), String.t()) :: :ok | {:error, term()}
  def navigate(pid, url) when is_pid(pid) and is_binary(url) do
    GenServer.call(pid, {:navigate, url}, @call_timeout)
  end

  @doc "Closes the window cleanly."
  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    GenServer.stop(pid, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    Process.set_label(:ab_desktop_window)
    url = Keyword.fetch!(opts, :url)
    wx_backend = Keyword.get(opts, :wx_backend, Wx)
    browser_backend = Keyword.get(opts, :browser_backend, Browser)
    backend_opts = Keyword.get(opts, :backend_opts, [])

    case open_with_fallback(url, wx_backend, browser_backend, backend_opts) do
      {:ok, mode, backend, handle} ->
        :telemetry.execute([:ab, :desktop, :open], %{count: 1}, %{mode: mode, rung: 27})
        {:ok, %{mode: mode, backend: backend, handle: handle, url: url}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, {:ok, %{mode: state.mode, url: state.url}}, state}
  end

  def handle_call({:navigate, url}, _from, state) do
    case state.backend.navigate(state.handle, url) do
      :ok -> {:reply, :ok, %{state | url: url}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state[:backend] && state[:handle] do
      state.backend.close(state.handle)
    end

    :ok
  end

  defp open_with_fallback(url, wx_backend, browser_backend, opts) do
    if wx_backend.available?() do
      case wx_backend.open(url, opts) do
        {:ok, handle} -> {:ok, :wx, wx_backend, handle}
        {:error, _} -> fallback_browser(url, browser_backend, opts)
      end
    else
      fallback_browser(url, browser_backend, opts)
    end
  end

  defp fallback_browser(url, browser_backend, opts) do
    case browser_backend.open(url, opts) do
      {:ok, handle} -> {:ok, :browser, browser_backend, handle}
      {:error, reason} -> {:error, reason}
    end
  end
end
