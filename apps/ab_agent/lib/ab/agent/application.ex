defmodule AB.Agent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_, _) do
    Process.set_label(:ab_agent_application)

    children = [
      %{
        Registry.child_spec(keys: :unique, name: AB.Agent.Registry)
        | start: {__MODULE__, :start_registry, []}
      },
      {Task.Supervisor, name: AB.Agent.Leases, max_children: 64},
      {Task.Supervisor, name: AB.Agent.Tasks, max_children: 64},
      {DynamicSupervisor, name: AB.Agent.Runs, strategy: :one_for_one, max_children: 32}
    ]

    Supervisor.start_link(children, name: AB.Agent.Supervisor, strategy: :rest_for_one)
  end

  @doc false
  def start_registry do
    start_registry(System.monotonic_time(:millisecond) + 1_000)
  end

  defp start_registry(deadline) do
    case Registry.start_link(keys: :unique, name: AB.Agent.Registry) do
      {:error, {:shutdown, {:failed_to_start_child, _, {:already_started, pid}}}} = error ->
        # A killed Registry supervisor can leave the old partition registered
        # until that partition processes its exit signal.
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} ->
            if System.monotonic_time(:millisecond) < deadline,
              do: start_registry(deadline),
              else: error
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            Process.demonitor(ref, [:flush])
            error
        end

      result ->
        result
    end
  end
end
