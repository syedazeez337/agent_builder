defmodule AB.Release.Application do
  @moduledoc """
  OTP application for `ab_release` (Milestone 6, Rung 28).

  Supervises `AB.Release.Drain` so release shutdown drains in-flight work
  in reverse dependency order (B14, W2, W7, W10).
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      AB.Release.Drain
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AB.Release.Supervisor)
  end
end
