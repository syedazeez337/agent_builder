defmodule AB.Agent.Tools.PwshSession do
  @moduledoc """
  Backward-compatible delegate to `AB.Tools.PwshSession`.

  The supervised persistent PowerShell session lives in `ab_tools` so both
  `ab_agent` and `ab_mcp` (`elish`) share a single implementation with zero
  duplication.
  """

  @doc "Child specification for starting a persistent PowerShell session."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  defdelegate child_spec(opts), to: AB.Tools.PwshSession

  @doc "Starts a supervised persistent PowerShell session."
  @spec start_link(keyword()) :: :gen_statem.start_ret()
  defdelegate start_link(opts), to: AB.Tools.PwshSession

  @doc "Executes `command` in `cwd` using a persistent PowerShell session for `key`."
  @spec exec(term(), String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  defdelegate exec(key, command, cwd, timeout_ms, max_output_bytes), to: AB.Tools.PwshSession

  @doc "Stops a running session for `key` if present."
  @spec stop(term()) :: :ok
  defdelegate stop(key), to: AB.Tools.PwshSession
end
