defmodule AB.Graph.Application do
  @moduledoc """
  OTP application for `:ab_graph`.

  Starts the registry, the start request broker, the guardian and worker task
  supervisors, and the default `AB.Graph.Runner` concurrency gate. Telemetry
  dispatch has an independent restart boundary.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    runner_opts = [
      name: AB.Graph.Runner,
      task_supervisor: AB.Graph.TaskSupervisor,
      starter_supervisor: AB.Graph.StarterSupervisor,
      label: :default
    ]

    children = [
      {Registry, keys: :unique, name: AB.Graph.Registry},
      AB.Graph.StartRequests,
      {Task.Supervisor, name: AB.Graph.StarterSupervisor},
      {Task.Supervisor, name: AB.Graph.TaskSupervisor},
      {AB.Graph.Runner, runner_opts}
    ]

    execution = %{
      id: AB.Graph.ExecutionSupervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :rest_for_one, name: AB.Graph.ExecutionSupervisor]]}
    }

    Supervisor.start_link(
      [AB.Graph.TelemetryDispatcher, execution],
      strategy: :one_for_one,
      name: AB.Graph.Supervisor
    )
  end
end
