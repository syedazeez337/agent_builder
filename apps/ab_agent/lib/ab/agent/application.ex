defmodule AB.Agent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_, _) do
    Process.set_label(:ab_agent_application)

    children = [
      %{
        Registry.child_spec(keys: :unique, name: AB.Agent.Registry)
        | start: {__MODULE__, :start_registry, []}
      },
      {Task.Supervisor, name: AB.Agent.Leases, max_children: 64},
      {Task.Supervisor, name: AB.Agent.Tasks, max_children: 64},
      {DynamicSupervisor, name: AB.Agent.Sessions, strategy: :one_for_one, max_children: 64},
      {DynamicSupervisor, name: AB.Agent.Runs, strategy: :one_for_one, max_children: 32}
    ]

    Supervisor.start_link(children, name: AB.Agent.Supervisor, strategy: :rest_for_one)
  end

  @doc false
  def start_registry do
    AB.Platform.start_registry(keys: :unique, name: AB.Agent.Registry)
  end
end
