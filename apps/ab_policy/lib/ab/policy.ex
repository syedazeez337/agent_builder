defmodule AB.Policy do
  @moduledoc """
  Project-wide policy checks for agent_builder.

  The main check is `AB.Policy.NativeAudit`, which keeps every dependency pure
  Erlang/Elixir. `smoke/0` is called by the release smoke test in CI.
  """

  @doc """
  Prints a one-line health summary and returns `:ok`.

  Used by the release smoke test: `bin/agent_builder eval "AB.Policy.smoke()"`.
  """
  @spec smoke() :: :ok
  def smoke do
    IO.puts(
      "agent_builder ok: otp=#{System.otp_release()} elixir=#{System.version()} os=#{os_family()}"
    )
  end

  @doc "Returns the operating system family as an atom."
  @spec os_family() :: :windows | :macos | :linux | :other_unix
  def os_family do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      {:unix, _} -> :other_unix
    end
  end
end
