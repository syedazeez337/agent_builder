defmodule AB.Team.DAG do
  @moduledoc """
  Task DAG validation and parallel ready-task scheduling using OTP `:digraph`
  and `:digraph_utils` (Rung 18).
  """

  alias AB.Team.Ownership

  @type task_spec :: %{
          required(:id) => String.t(),
          required(:worker) => String.t(),
          required(:brief) => String.t(),
          optional(:depends_on) => [String.t()],
          optional(:paths) => [String.t()]
        }

  @doc """
  Validates that `tasks` form an acyclic DAG with unique IDs, valid dependency
  references, assigned workers present in `ownership`, and task paths strictly
  within each worker's write ownership.

  Returns `{:ok, topological_order}` or `{:error, reason}`.
  """
  @spec validate([task_spec()], Ownership.ownership_map(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def validate(tasks, ownership, opts \\ [])
  def validate([], _ownership, _opts), do: {:error, :empty_task_dag}

  def validate(tasks, ownership, opts) when is_list(tasks) and is_map(ownership) do
    ids = Enum.map(tasks, &Map.get(&1, :id))

    cond do
      Enum.any?(ids, &(not is_binary(&1) or &1 == "")) ->
        {:error, :invalid_task_id}

      length(ids) != length(Enum.uniq(ids)) ->
        {:error, {:duplicate_task_ids, ids -- Enum.uniq(ids)}}

      true ->
        id_set = MapSet.new(ids)

        with :ok <- validate_tasks_against_ownership(tasks, id_set, ownership, opts) do
          check_acyclic_and_sort(tasks)
        end
    end
  end

  @doc """
  Returns tasks that are `:pending` and whose `depends_on` tasks are all `:completed`.
  """
  @spec ready_tasks([task_spec()], %{String.t() => atom()}) :: [task_spec()]
  def ready_tasks(tasks, statuses) when is_list(tasks) and is_map(statuses) do
    Enum.filter(tasks, fn task ->
      Map.get(statuses, task.id, :pending) == :pending and
        Enum.all?(Map.get(task, :depends_on, []), fn dep ->
          Map.get(statuses, dep) == :completed
        end)
    end)
  end

  defp validate_tasks_against_ownership(tasks, id_set, ownership, opts) do
    Enum.reduce_while(tasks, :ok, fn task, :ok ->
      worker = Map.get(task, :worker)
      deps = Map.get(task, :depends_on, [])
      paths = Map.get(task, :paths, [])

      cond do
        not is_binary(worker) or not Map.has_key?(ownership, worker) ->
          {:halt, {:error, {:unknown_worker, task.id, worker}}}

        not is_list(deps) ->
          {:halt, {:error, {:invalid_dependencies, task.id}}}

        Enum.any?(deps, &(not MapSet.member?(id_set, &1))) ->
          missing = Enum.reject(deps, &MapSet.member?(id_set, &1))
          {:halt, {:error, {:missing_dependencies, task.id, missing}}}

        task.id in deps ->
          {:halt, {:error, {:self_dependency, task.id}}}

        true ->
          case Ownership.verify_touched_paths(ownership, worker, paths, opts) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, {:task_ownership_violation, task.id, reason}}}
          end
      end
    end)
  end

  defp check_acyclic_and_sort(tasks) do
    g = :digraph.new()

    try do
      Enum.each(tasks, &:digraph.add_vertex(g, &1.id))

      Enum.each(tasks, fn task ->
        Enum.each(Map.get(task, :depends_on, []), fn dep ->
          :digraph.add_edge(g, dep, task.id)
        end)
      end)

      if :digraph_utils.is_acyclic(g) do
        {:ok, :digraph_utils.topsort(g)}
      else
        {:error, :cyclic_task_dag}
      end
    after
      :digraph.delete(g)
    end
  end
end
