defmodule AB.Summary.Application do
  @moduledoc "OTP application for `ab_summary` (Rung 25)."

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Task.Supervisor, name: AB.Summary.TaskSupervisor}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Summary.Supervisor)
  end
end
