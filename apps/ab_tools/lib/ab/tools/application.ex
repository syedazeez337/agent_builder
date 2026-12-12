defmodule AB.Tools.Application do
  @moduledoc false
  use Application

  alias AB.Observe.Label

  @impl Application
  def start(_type, _args) do
    Label.set(:tools_application)

    children = [
      {Registry, keys: :unique, name: AB.Tools.SessionRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: AB.Tools.SessionSupervisor},
      {Task.Supervisor, name: AB.Tools.TaskSupervisor, max_children: 64},
      {AB.Tools.Registry, name: AB.Tools.Registry},
      {AB.Tools.Native.PathLock, name: AB.Tools.Native.PathLock},
      {AB.Tools.FileCache, name: AB.Tools.FileCache}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Tools.Supervisor)
  end
end
