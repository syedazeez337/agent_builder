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

  @provider_secret_env_vars ~w(OPENROUTER_API_KEY NUMES_API_KEY CROWLLM_API_KEY ANTHROPIC_API_KEY)
  @forge_secret_env_vars ~w(AB_FORGE_READ_TOKEN AB_FORGE_WRITE_TOKEN)

  @doc "Returns the default case sensitivity for path comparison on this OS."
  @spec case_sensitive_paths?() :: boolean()
  def case_sensitive_paths?, do: os_family() in [:linux, :other_unix]

  @doc "Returns the environment variable names that carry model provider secrets."
  @spec provider_secret_env_vars() :: [String.t()]
  def provider_secret_env_vars, do: @provider_secret_env_vars

  @doc "Returns the environment variable names that carry forge access tokens."
  @spec forge_secret_env_vars() :: [String.t()]
  def forge_secret_env_vars, do: @forge_secret_env_vars

  @doc """
  Starts a `Registry` and waits briefly if an old partition from a killed
  supervisor is still exiting under the same name.
  """
  @spec start_registry(keyword(), pos_integer()) :: Supervisor.on_start()
  def start_registry(opts, timeout_ms \\ 1_000)
      when is_list(opts) and is_integer(timeout_ms) and timeout_ms > 0 do
    do_start_registry(opts, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp do_start_registry(opts, deadline) do
    case Registry.start_link(opts) do
      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, pid}}}} = error ->
        # A killed Registry supervisor can leave the old partition registered
        # until that partition processes its exit signal.
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} ->
            if System.monotonic_time(:millisecond) < deadline,
              do: do_start_registry(opts, deadline),
              else: error
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            Process.demonitor(ref, [:flush])
            error
        end

      result ->
        result
    end
  end
end
