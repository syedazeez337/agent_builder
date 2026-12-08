defmodule AB.LSP.Application do
  @moduledoc "OTP application for `ab_lsp` (Rung 26)."

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AB.LSP.Registry},
      {DynamicSupervisor, name: AB.LSP.ClientSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: AB.LSP.Supervisor)
  end
end
