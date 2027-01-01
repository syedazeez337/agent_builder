defmodule AB.Index.Application do
  @moduledoc """
  OTP application for `ab_index` (Rung 20).

  Supervises the repository index registry, per-repository store processes,
  and a bounded task supervisor for parallel file ingestion and parsing.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AB.Index.Registry},
      {Task.Supervisor, name: AB.Index.TaskSupervisor},
      {DynamicSupervisor, name: AB.Index.StoreSupervisor, strategy: :one_for_one},
      AB.Index.Hoard,
      {Registry, keys: :unique, name: AB.LSP.Registry},
      {DynamicSupervisor, name: AB.LSP.ClientSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.Index.Supervisor)
  end
end
