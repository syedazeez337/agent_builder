defmodule AB.Release.Service do
  @moduledoc """
  Per-user background service definition generator for Windows, macOS, and Linux (Rung 28).

  Generates:
  * `:windows` — PowerShell per-user Scheduled Task registration script (restart on failure, no admin required)
  * `:macos`   — `launchd` user agent plist (`~/Library/LaunchAgents/io.agentbuilder.daemon.plist`)
  * `:linux`   — `systemd` user unit (`~/.config/systemd/user/agent-builder.service`)
  """

  alias AB.Platform
  alias AB.Platform.Files

  @doc "Renders the per-user background service definition for `os` (`:windows | :macos | :linux`)."
  @spec render(Platform.os_family(), keyword()) ::
          {:ok, %{filename: String.t(), content: String.t()}}
  def render(os \\ Platform.os_family(), opts \\ [])

  def render(:windows, opts) do
    release_bin = Keyword.fetch!(opts, :release_bin)
    task_name = Keyword.get(opts, :service_name, "AgentBuilderUserService")
    port = Keyword.get(opts, :port, 4040)

    content = """
    # Per-user Windows Scheduled Task for Agent Builder (no admin required)
    $action = New-ScheduledTaskAction -Execute '#{release_bin}' -Argument 'start'
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName '#{task_name}' -Action $action -Trigger $trigger -Settings $settings -Force
    # Loopback UI port: #{port}
    """

    {:ok, %{filename: "#{task_name}.ps1", content: content}}
  end

  def render(:macos, opts) do
    release_bin = Keyword.fetch!(opts, :release_bin)
    label = Keyword.get(opts, :service_name, "io.agentbuilder.daemon")
    port = Keyword.get(opts, :port, 4040)

    content = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>#{label}</string>
      <key>ProgramArguments</key>
      <array>
        <string>#{release_bin}</string>
        <string>start</string>
      </array>
      <key>EnvironmentVariables</key>
      <dict>
        <key>AB_WEB_PORT</key><string>#{port}</string>
      </dict>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><true/>
    </dict>
    </plist>
    """

    {:ok, %{filename: "#{label}.plist", content: content}}
  end

  def render(:linux, opts) do
    release_bin = Keyword.fetch!(opts, :release_bin)
    name = Keyword.get(opts, :service_name, "agent-builder")
    port = Keyword.get(opts, :port, 4040)

    content = """
    [Unit]
    Description=Agent Builder Local Factory and Code Explorer
    After=network.target

    [Service]
    Type=simple
    Environment=AB_WEB_PORT=#{port}
    ExecStart=#{release_bin} start
    ExecStop=#{release_bin} stop
    Restart=on-failure
    RestartSec=5

    [Install]
    WantedBy=default.target
    """

    {:ok, %{filename: "#{name}.service", content: content}}
  end

  @doc "Writes the generated per-user service file into `output_dir`."
  @spec write(Path.t(), Platform.os_family(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def write(output_dir, os \\ Platform.os_family(), opts \\ []) do
    with {:ok, %{filename: name, content: content}} <- render(os, opts),
         :ok <- File.mkdir_p(output_dir) do
      Files.write(Path.join(output_dir, name), content)
    end
  end
end
