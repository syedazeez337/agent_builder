defmodule AB.Team.Plan do
  @moduledoc """
  Validated, freezeable team execution plan binding disjoint worker write
  ownership and an acyclic task DAG to a canonical SHA-256 `plan_hash` (Rung 18).
  """

  alias AB.Data.Hash
  alias AB.Team.{DAG, Ownership}

  @type t :: %__MODULE__{
          goal: String.t(),
          version: pos_integer(),
          ownership: Ownership.ownership_map(),
          tasks: [DAG.task_spec()],
          topo_order: [String.t()],
          frozen?: boolean(),
          plan_hash: String.t() | nil
        }

  @enforce_keys [:goal, :ownership, :tasks, :topo_order]
  defstruct [
    :goal,
    :ownership,
    :tasks,
    :topo_order,
    version: 1,
    frozen?: false,
    plan_hash: nil
  ]

  @doc """
  Constructs and validates a draft plan (disjoint ownership + acyclic DAG).
  """
  @spec new(String.t(), Ownership.ownership_map(), [DAG.task_spec()], keyword()) ::
          {:ok, t()} | {:error, term()}
  def new(goal, ownership, tasks, opts \\ [])
      when is_binary(goal) and is_map(ownership) and is_list(tasks) do
    version = Keyword.get(opts, :version, 1)

    with true <- String.trim(goal) != "" || {:error, :empty_goal},
         {:ok, norm_ownership} <- Ownership.validate_disjoint(ownership, opts),
         {:ok, topo_order} <- DAG.validate(tasks, norm_ownership, opts) do
      normalized_tasks =
        Enum.map(tasks, fn t ->
          %{
            id: t.id,
            worker: t.worker,
            brief: t.brief,
            depends_on: Enum.sort(Map.get(t, :depends_on, [])),
            paths: Enum.sort(Map.get(t, :paths, []))
          }
        end)

      {:ok,
       %__MODULE__{
         goal: String.trim(goal),
         version: version,
         ownership: norm_ownership,
         tasks: normalized_tasks,
         topo_order: topo_order,
         frozen?: false,
         plan_hash: nil
       }}
    end
  end

  @doc """
  Freezes a validated plan, computing its canonical `"sha256:<hex>"` digest.
  """
  @spec freeze(t()) :: {:ok, t()}
  def freeze(%__MODULE__{} = plan) do
    canonical =
      JSON.encode!(%{
        "goal" => plan.goal,
        "version" => plan.version,
        "ownership" => plan.ownership,
        "tasks" =>
          Enum.map(plan.tasks, fn t ->
            %{
              "id" => t.id,
              "worker" => t.worker,
              "brief" => t.brief,
              "depends_on" => t.depends_on,
              "paths" => t.paths
            }
          end)
      })

    hash = "sha256:" <> Hash.sha256(canonical)
    {:ok, %{plan | frozen?: true, plan_hash: hash}}
  end

  @doc "Returns the sorted list of worker IDs declared in `plan`."
  @spec workers(t()) :: [String.t()]
  def workers(%__MODULE__{ownership: ownership}) do
    ownership |> Map.keys() |> Enum.sort()
  end
end
