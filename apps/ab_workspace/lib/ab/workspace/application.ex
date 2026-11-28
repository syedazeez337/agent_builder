defmodule AB.Workspace.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [{Registry, keys: :unique, name: AB.Workspace.Registry}],
      strategy: :one_for_one,
      name: AB.Workspace.Supervisor
    )
  end
end
