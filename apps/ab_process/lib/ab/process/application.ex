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

    children = [
      {Registry, keys: :unique, name: AB.Process.Registry},
      {Task.Supervisor, name: AB.Process.Tasks, max_children: 64},
      {Task.Supervisor, name: AB.Process.Receipts, max_children: 32},
      {AB.Process.Guardian, root: root, helper: helper},
      AB.Process.WinDaemon,
      {AB.Process.WarmPool, helper: helper},
      {DynamicSupervisor, name: AB.Process.Children, strategy: :one_for_one, max_children: 32},
      {Task.Supervisor, name: AB.Process.AdmissionLaunchers, max_children: 64},
      AB.Process.Admissions
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.Process.Supervisor)
  end
end
