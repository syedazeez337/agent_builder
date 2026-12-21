defmodule AB.Observe.Application do
  @moduledoc """
  Starts the fault-injection registry and the task supervisor used for
  diagnostics and chaos load.

  The two children are independent, so the strategy is `one_for_one`.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    ensure_dedup_table()

    children = [
      AB.Observe.Fault.Server,
      {Task.Supervisor, name: AB.Observe.TaskSupervisor},
      AB.Release.Drain
    ]

    Supervisor.start_link(children,
      strategy: :one_for_one,
      max_restarts: 3,
      max_seconds: 5,
      name: AB.Observe.Supervisor
    )
  end

  defp ensure_dedup_table do
    case :ets.whereis(:ab_observe_telemetry_dedup) do
      :undefined ->
        :ets.new(:ab_observe_telemetry_dedup, [
          :named_table,
          :public,
          :set,
          {:write_concurrency, true}
        ])

      _ ->
        :ok
    end
  end
end
