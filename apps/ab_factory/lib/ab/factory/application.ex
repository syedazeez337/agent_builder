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
        {Task.Supervisor, name: AB.Factory.Tasks, max_children: 2},
        {DynamicSupervisor, name: AB.Factory.Issues, max_children: 1}
      ],
      strategy: :rest_for_one,
      name: AB.Factory.Supervisor
    )
  end

  @doc false
  @spec start_registry() :: Supervisor.on_start()
  def start_registry do
    opts = [keys: :unique, name: AB.Factory.Registry]

    case Registry.start_link(opts) do
      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, pid}}}} = error ->
        # A killed Registry can lose its name before its partition exits.
        # Wait for that partition instead of spending the restart budget.
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> Registry.start_link(opts)
        after
          1_000 ->
            Process.demonitor(ref, [:flush])
            error
        end

      result ->
        result
    end
  end
end
