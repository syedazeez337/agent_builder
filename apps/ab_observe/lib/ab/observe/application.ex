defmodule AB.Observe.Application do
  @moduledoc """
  Starts the fault-injection registry and the task supervisor used for
  diagnostics and chaos load.

  The two children are independent, so the strategy is `one_for_one`.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    children = [
      AB.Observe.Fault.Server,
      {Task.Supervisor, name: AB.Observe.TaskSupervisor}
    ]

    Supervisor.start_link(children,
      strategy: :one_for_one,
      max_restarts: 3,
      max_seconds: 5,
      name: AB.Observe.Supervisor
    )
  end
end
