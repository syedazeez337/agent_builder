defmodule AB.MCP.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: AB.MCP.ClientSupervisor, strategy: :one_for_one},
      AB.MCP.Server.SessionStore
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.MCP.Supervisor)
  end
end
