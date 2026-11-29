defmodule AB.Provider.Application do
  @moduledoc "Supervises the provider's local cooldown cache."

  use Application

  @impl true
  @spec start(Application.start_type(), term()) :: Supervisor.on_start()
  def start(_type, _args) do
    Supervisor.start_link([AB.Provider.Failover.Cooldowns],
      strategy: :one_for_one,
      name: AB.Provider.Supervisor
    )
  end
end
