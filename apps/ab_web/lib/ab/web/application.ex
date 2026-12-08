defmodule AB.Web.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: AB.Web.PubSub},
      AB.Web.Console.Hub,
      AB.Web.Explorer.Workspace,
      AB.Web.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Web.Supervisor)
  end
end
