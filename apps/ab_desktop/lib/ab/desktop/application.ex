defmodule AB.Desktop.Application do
  @moduledoc """
  OTP application for `ab_desktop` (Rung 27).

  Supervises desktop window processes completely separately from `AB.Web` and
  `AB.HTTP`, so a native window crash never affects the local server (W1).
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: AB.Desktop.WindowSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Desktop.Supervisor)
  end
end
