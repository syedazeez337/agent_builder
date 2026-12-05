defmodule AB.Process.Application do
  @moduledoc false
  use Application

  alias AB.Process.Transport

  @impl true
  def start(_type, _args) do
    configured =
      Application.get_env(:ab_process, :state_dir) || System.get_env("AB_PROCESS_STATE_DIR")

    home = System.user_home() || System.get_env("USER") || System.get_env("USERNAME")
    root = Transport.state_dir(configured, System.tmp_dir(), home)
    helper = Transport.helper_config()

    backend =
      if AB.Platform.os_family() == :windows,
        do: Application.get_env(:ab_process, :windows_backend, :per_job),
        else: :per_job

    launcher =
      if backend == :warm do
        [{Task.Supervisor, name: AB.Process.Launcher.Tasks, max_children: 1}, AB.Process.Launcher]
      else
        []
      end

    children =
      [
        {Registry, keys: :unique, name: AB.Process.Registry},
        {Task.Supervisor, name: AB.Process.Tasks, max_children: 64},
        {Task.Supervisor, name: AB.Process.Receipts, max_children: 32},
        {AB.Process.Guardian, root: root, helper: helper, windows_backend: backend}
      ] ++
        launcher ++
        [
          {DynamicSupervisor,
           name: AB.Process.Children, strategy: :one_for_one, max_children: 32},
          AB.Process.Admissions
        ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.Process.Supervisor)
  end
end
