defmodule AB.Observe.Diagnostics.System do
  @moduledoc """
  Built-in check: the host and runtime.

  Reports the OS family, the OTP and Elixir versions, the schedulers, and
  whether the guardian prerequisite (rung 2) is on the PATH: `pwsh` on
  Windows, `sh` elsewhere. A missing prerequisite is an `:error`, because
  the process runner cannot reap orphaned children without it.

  Check options (for tests):

  * `:os` - the OS family to assume (default `AB.Platform.os_family/0`).
  * `:path` - the PATH to search, passed to `AB.Platform.Executable.resolve/2`.
    To simulate Unix on Windows, pass an absolute native test directory.
  """

  @behaviour AB.Observe.Diagnostics.Check

  alias AB.Platform.Executable
  alias AB.Platform.Executable.Adapter

  @impl AB.Observe.Diagnostics.Check
  @doc "Returns `\"system\"`."
  @spec name() :: String.t()
  def name, do: "system"

  @impl AB.Observe.Diagnostics.Check
  @doc "Collects host and runtime facts and looks up the guardian program."
  @spec run(keyword()) :: {AB.Observe.Diagnostics.Check.status(), String.t(), map()}
  def run(opts) do
    host = AB.Platform.os_family()
    os = Keyword.get(opts, :os, host)
    program = guardian_program(os)

    guardian =
      case resolve_guardian(program, opts[:path], os, host) do
        {:ok, %Executable{path: path}} -> %{"program" => program, "found" => true, "path" => path}
        {:error, reason} -> %{"program" => program, "found" => false, "reason" => inspect(reason)}
      end

    details = %{
      "os_family" => Atom.to_string(os),
      "otp_release" => List.to_string(:erlang.system_info(:otp_release)),
      "otp_version" => otp_version(),
      "erts_version" => List.to_string(:erlang.system_info(:version)),
      "elixir_version" => System.version(),
      "schedulers" => :erlang.system_info(:schedulers),
      "schedulers_online" => :erlang.system_info(:schedulers_online),
      "dirty_cpu_schedulers" => :erlang.system_info(:dirty_cpu_schedulers),
      "dirty_io_schedulers" => :erlang.system_info(:dirty_io_schedulers),
      "guardian" => guardian
    }

    summary =
      "#{os}, OTP #{details["otp_version"]}, Elixir #{details["elixir_version"]}, " <>
        "#{details["schedulers_online"]} schedulers, " <>
        if(guardian["found"], do: "#{program} found", else: "#{program} missing")

    {if(guardian["found"], do: :ok, else: :error), summary, details}
  end

  defp guardian_program(:windows), do: "pwsh"
  defp guardian_program(_unix), do: "sh"

  defp resolve_guardian(program, dir, os, :windows) when os != :windows and is_binary(dir) do
    if Path.type(dir) == :absolute and File.dir?(dir) do
      # Unix PATH splitting would interpret the drive colon as a separator.
      # The native fixture also has no Unix executable permission to read.
      adapter = %Adapter{os_family: fn -> os end, stat: &unix_fixture_stat/1}
      Executable.resolve(Path.join(dir, program), adapter: adapter)
    else
      Executable.resolve(program, path: dir, adapter: %Adapter{os_family: fn -> os end})
    end
  end

  defp resolve_guardian(program, path, os, _host) do
    opts = if is_nil(path), do: [], else: [path: path]
    Executable.resolve(program, [adapter: %Adapter{os_family: fn -> os end}] ++ opts)
  end

  defp unix_fixture_stat(path) do
    with {:ok, stat} <- File.stat(path), do: {:ok, %{stat | mode: Bitwise.bor(stat.mode, 0o111)}}
  end

  # OTP_VERSION carries the patch level; otp_release is only the major.
  defp otp_version do
    release = List.to_string(:erlang.system_info(:otp_release))
    path = Path.join([to_string(:code.root_dir()), "releases", release, "OTP_VERSION"])

    case AB.Platform.Files.read(path, retries: 0) do
      {:ok, version} -> String.trim(version)
      {:error, _} -> release
    end
  end
end
