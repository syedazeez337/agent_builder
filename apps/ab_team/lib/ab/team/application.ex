defmodule AB.Team.Application do
  @moduledoc """
  OTP application for `ab_team` (Rung 18: Team runtime).

  Supervises the unique run registry, a `Task.Supervisor` for isolated
  parallel worker tasks, and a `DynamicSupervisor` for per-run `:gen_statem`
  coordinators.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AB.Team.Registry},
      {Task.Supervisor, name: AB.Team.WorkerSupervisor},
      {DynamicSupervisor, name: AB.Team.RunSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.Team.Supervisor)
  end
end
