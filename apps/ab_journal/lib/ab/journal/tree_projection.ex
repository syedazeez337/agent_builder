defmodule AB.Journal.TreeProjection do
  @moduledoc """
  Immutable DAG tree projection for agent sessions (#138).

  Keeps the underlying `disk_log` 100% append-only while indexing turn nodes by
  `node_id`, `parent_id`, `branch_id`, and optional `git_tree_oid`, enabling
  instant branching, rollback to the last green checkpoint, and concise Failure
  Epitaphs without losing audit history.
  """

  alias AB.Data.ID
  alias AB.Observe.Telemetry

  @type node_entry :: %{
          required(:node_id) => String.t(),
          required(:parent_id) => String.t() | nil,
          required(:branch_id) => String.t(),
          optional(:git_tree_oid) => String.t() | nil,
          optional(:epitaph) => String.t() | nil,
          optional(:turn) => non_neg_integer()
        }

  @type t :: %__MODULE__{
          nodes: %{optional(String.t()) => node_entry()},
          heads: %{optional(String.t()) => String.t()},
          active_branch: String.t()
        }

  defstruct nodes: %{}, heads: %{}, active_branch: "main"

  @doc "Creates a new empty tree projection."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Appends a checkpoint node to the active branch."
  @spec append(t(), keyword()) :: {t(), node_entry()}
  def append(%__MODULE__{} = tree, attrs \\ []) when is_list(attrs) do
    branch = Keyword.get(attrs, :branch_id, tree.active_branch)
    parent = Keyword.get(attrs, :parent_id, Map.get(tree.heads, branch))
    node_id = Keyword.get(attrs, :node_id, ID.new!())

    entry = %{
      node_id: node_id,
      parent_id: parent,
      branch_id: branch,
      git_tree_oid: Keyword.get(attrs, :git_tree_oid),
      epitaph: Keyword.get(attrs, :epitaph),
      turn: Keyword.get(attrs, :turn, 0)
    }

    next = %{
      tree
      | nodes: Map.put(tree.nodes, node_id, entry),
        heads: Map.put(tree.heads, branch, node_id),
        active_branch: branch
    }

    {next, entry}
  end

  @doc """
  Forks a new branch from an existing ancestor `parent_id`, optionally attaching
  a concise Failure Epitaph describing what the abandoned branch tried.
  """
  @spec fork(t(), String.t(), String.t(), keyword()) ::
          {:ok, t(), node_entry()} | {:error, :node_not_found}
  def fork(%__MODULE__{nodes: nodes} = tree, parent_id, new_branch_id, opts \\ [])
      when is_binary(parent_id) and is_binary(new_branch_id) do
    case Map.fetch(nodes, parent_id) do
      {:ok, parent} ->
        {next, entry} =
          append(tree,
            branch_id: new_branch_id,
            parent_id: parent_id,
            git_tree_oid: Keyword.get(opts, :git_tree_oid, parent.git_tree_oid),
            epitaph: Keyword.get(opts, :epitaph),
            turn: parent.turn
          )

        Telemetry.execute(
          [:ab, :journal, :branch, :fork],
          %{turn: parent.turn},
          %{parent_id: parent_id, branch_id: new_branch_id}
        )

        {:ok, next, entry}

      :error ->
        {:error, :node_not_found}
    end
  end

  @doc "Returns the ordered root-to-head lineage of `branch_id` (default active branch)."
  @spec lineage(t(), String.t() | nil) :: [node_entry()]
  def lineage(%__MODULE__{} = tree, branch_id \\ nil) do
    branch = branch_id || tree.active_branch

    case Map.get(tree.heads, branch) do
      nil -> []
      head_id -> walk_up(tree.nodes, head_id, MapSet.new(), [])
    end
  end

  @doc "Returns all branch names currently tracked in the projection."
  @spec branches(t()) :: [String.t()]
  def branches(%__MODULE__{heads: heads}), do: heads |> Map.keys() |> Enum.sort()

  defp walk_up(_nodes, nil, _seen, acc), do: acc

  defp walk_up(nodes, node_id, seen, acc) do
    if MapSet.member?(seen, node_id) do
      acc
    else
      case Map.get(nodes, node_id) do
        nil -> acc
        entry -> walk_up(nodes, entry.parent_id, MapSet.put(seen, node_id), [entry | acc])
      end
    end
  end
end
