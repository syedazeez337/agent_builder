defmodule AB.Desktop.Backend.Browser do
  @moduledoc """
  Cross-platform system browser fallback when `:wx` or `:wxWebView` is unavailable (Rung 27).

  Spawns the OS browser opener using argument lists via `AB.Platform.Executable`
  and `AB.Process` (never shell strings).
  """

  @behaviour AB.Desktop.Backend

  alias AB.Platform
  alias AB.Platform.Executable

  @impl true
  def available?, do: true

  @impl true
  def open(url, opts \\ []) when is_binary(url) do
    if valid_local_url?(url) do
      launcher = Keyword.get(opts, :launcher, &launch_os_browser/1)

      case launcher.(url) do
        :ok -> {:ok, %{url: url, mode: :browser}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_url}
    end
  end

  @impl true
  def navigate(handle, url) when is_binary(url) do
    case open(url) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {reason, handle}}
    end
  end

  @impl true
  def close(_handle), do: :ok

  @doc "Returns the OS-specific command and argument list for opening `url`."
  @spec browser_command(Platform.os_family(), String.t()) :: {String.t(), [String.t()]}
  def browser_command(:windows, url),
    do: {"pwsh", ["-NoProfile", "-Command", "Start-Process", url]}

  def browser_command(:macos, url), do: {"open", [url]}
  def browser_command(:linux, url), do: {"xdg-open", [url]}

  defp launch_os_browser(url) do
    {cmd, args} = browser_command(Platform.os_family(), url)

    with {:ok, exe} <- Executable.resolve(cmd),
         {:ok, launch} <- Executable.prepare(exe, args, ""),
         {:ok, _job} <- AB.Process.start(launch, timeout: 10_000, format: :lines) do
      :ok
    end
  end

  defp valid_local_url?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host in ["127.0.0.1", "localhost", "::1"] ->
        true

      _ ->
        false
    end
  end
end
