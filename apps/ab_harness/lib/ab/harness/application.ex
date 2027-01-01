defmodule AB.Harness.Application do
  @moduledoc false
  use Application

  @max_concurrent_runs 32
  @max_concurrent_probes 64

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AB.Harness.Registry},
      {DynamicSupervisor,
       name: AB.Harness.Runs, strategy: :one_for_one, max_children: @max_concurrent_runs},
      {Task.Supervisor, name: AB.Harness.Tasks, max_children: @max_concurrent_probes},
      {Task.Supervisor, name: AB.Factory.PortfolioTasks, max_children: 8}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Harness.Supervisor)
  end
end
