defmodule AB.Policy do
  @moduledoc """
  Project-wide policy checks for agent_builder.

  The main check is `AB.Policy.NativeAudit`, which keeps every dependency pure
  Erlang/Elixir. `smoke/0` is called by the release smoke test in CI.
  """

  @doc """
  Prints a one-line health summary and returns `:ok`.

  The release smoke test calls it over RPC on a started release
  (`bin/agent_builder rpc "AB.Policy.smoke()"`) and requires `started=true`.
  """
  @spec smoke() :: :ok
  def smoke do
    IO.puts(
      "agent_builder ok: otp=#{System.otp_release()} elixir=#{System.version()} " <>
        "os=#{os_family()} started=#{started?()}"
    )
  end

  @doc "Returns true when the `:ab_policy` application is started in this node."
  @spec started?() :: boolean()
  def started? do
    List.keymember?(Application.started_applications(), :ab_policy, 0)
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
