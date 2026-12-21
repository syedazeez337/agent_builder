defmodule AB.Factory.Application do
  @moduledoc "Supervises the factory registry, its bounded issue runner and effect tasks."
  use Application

  @impl Application
  @spec start(Application.start_type(), term()) :: Supervisor.on_start()
  def start(_type, _args) do
    Supervisor.start_link(
      [
        Supervisor.child_spec({Registry, keys: :unique, name: AB.Factory.Registry},
          start: {__MODULE__, :start_registry, []}
        ),
        {Task.Supervisor, name: AB.Factory.Tasks, max_children: 32},
        {Task.Supervisor, name: AB.Factory.PortfolioTasks, max_children: 8},
        {Task.Supervisor, name: AB.Factory.DispatchTasks, max_children: 16},
        {DynamicSupervisor, name: AB.Factory.Issues, max_children: 16},
        {DynamicSupervisor, name: AB.Factory.Dispatchers, max_children: 8}
      ],
      strategy: :rest_for_one,
      name: AB.Factory.Supervisor
    )
  end

  @doc false
  @spec start_registry() :: Supervisor.on_start()
  def start_registry do
    AB.Platform.start_registry(keys: :unique, name: AB.Factory.Registry)
  end
end
