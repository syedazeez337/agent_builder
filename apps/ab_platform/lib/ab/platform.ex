defmodule AB.Platform do
  @moduledoc """
  Host operating system conventions used by the platform layer.

  See `AB.Platform.Path` for native paths, `AB.Platform.Executable` for
  launch preparation and `AB.Platform.Files` for staged file publication.
  """

  @type os_family :: :windows | :macos | :linux | :other_unix

  @doc "Returns the host operating system family."
  @spec os_family() :: os_family()
  def os_family do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      {:unix, _} -> :other_unix
    end
  end

  @doc "Returns the default case sensitivity for path comparison on this OS."
  @spec case_sensitive_paths?() :: boolean()
  def case_sensitive_paths?, do: os_family() in [:linux, :other_unix]
end
