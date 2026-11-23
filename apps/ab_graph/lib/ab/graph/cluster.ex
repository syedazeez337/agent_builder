defmodule AB.Graph.Cluster do
  @moduledoc """
  A logical grouping of nodes in an `AB.Graph`, such as an application or directory.

  Clusters may nest by setting `:parent` to another cluster identifier.
  """

  alias AB.Graph.Budget

  @enforce_keys [:id]
  defstruct [
    :id,
    label: "",
    parent: nil,
    kind: nil,
    meta: %{}
  ]

  @typedoc "A validated graph cluster."
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          parent: String.t() | nil,
          kind: atom() | String.t() | nil,
          meta: map()
        }

  @typedoc "Cluster validation failure reasons."
  @type validation_error ::
          {:invalid_cluster_id, term()}
          | {:invalid_label, term()}
          | {:budget_exceeded, :max_label_bytes, non_neg_integer(), pos_integer()}
          | {:invalid_parent_id, term()}
          | {:self_parent_cluster, String.t()}
          | {:invalid_kind, term()}
          | {:invalid_meta, term()}
          | {:invalid_attrs, term()}

  @doc """
  Builds and validates a cluster from an identifier and optional attributes.

  When `:label` is omitted or `nil`, it defaults to `id`.
  """
  @spec new(String.t(), keyword() | map()) :: {:ok, t()} | {:error, validation_error()}
  def new(id, attrs \\ []) do
    with {:ok, map} <- normalize_attrs(attrs),
         :ok <- validate_id(id),
         {:ok, label} <- resolve_label(id, Map.get(map, :label)),
         :ok <- validate_parent(id, Map.get(map, :parent)),
         :ok <- validate_kind(Map.get(map, :kind)),
         :ok <- validate_meta(Map.get(map, :meta, %{})) do
      {:ok,
       %__MODULE__{
         id: id,
         label: label,
         parent: Map.get(map, :parent),
         kind: Map.get(map, :kind),
         meta: Map.get(map, :meta, %{})
       }}
    end
  end

  @doc "Validates a cluster struct against default or custom budgets."
  @spec validate(t(), Budget.t()) :: :ok | {:error, validation_error()}
  def validate(cluster, budget \\ Budget.default())

  def validate(%__MODULE__{} = cluster, %Budget{} = budget) do
    with :ok <- validate_id(cluster.id, budget.max_id_bytes),
         :ok <- validate_label(cluster.label, budget.max_label_bytes),
         :ok <- validate_parent(cluster.id, cluster.parent, budget.max_id_bytes),
         :ok <- validate_kind(cluster.kind) do
      validate_meta(cluster.meta)
    end
  end

  def validate(%__MODULE__{}, other), do: {:error, {:invalid_option, :budget, other}}
  def validate(other, _budget), do: {:error, {:invalid_cluster, other}}

  defp normalize_attrs(attrs) when is_map(attrs), do: {:ok, attrs}

  defp normalize_attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      {:ok, Map.new(attrs)}
    else
      {:error, {:invalid_attrs, attrs}}
    end
  end

  defp normalize_attrs(other), do: {:error, {:invalid_attrs, other}}

  defp resolve_label(id, nil), do: {:ok, id}

  defp resolve_label(_id, label) do
    with :ok <- validate_label(label, Budget.max_label_bytes()) do
      {:ok, label}
    end
  end

  defp validate_id(id, max_bytes \\ Budget.max_id_bytes()) do
    if Budget.valid_id?(id, max_bytes), do: :ok, else: {:error, {:invalid_cluster_id, id}}
  end

  defp validate_label(label, max_bytes) when is_binary(label) do
    cond do
      not String.valid?(label) ->
        {:error, {:invalid_label, label}}

      byte_size(label) > max_bytes ->
        {:error, {:budget_exceeded, :max_label_bytes, byte_size(label), max_bytes}}

      true ->
        :ok
    end
  end

  defp validate_label(other, _max_bytes), do: {:error, {:invalid_label, other}}

  defp validate_parent(id, parent, max_bytes \\ Budget.max_id_bytes())
  defp validate_parent(_id, nil, _max_bytes), do: :ok
  defp validate_parent(id, id, _max_bytes), do: {:error, {:self_parent_cluster, id}}

  defp validate_parent(_id, parent, max_bytes) do
    if Budget.valid_id?(parent, max_bytes) do
      :ok
    else
      {:error, {:invalid_parent_id, parent}}
    end
  end

  defp validate_kind(nil), do: :ok

  defp validate_kind(kind) when is_atom(kind) do
    if Budget.valid_id?(Atom.to_string(kind), 128) do
      :ok
    else
      {:error, {:invalid_kind, kind}}
    end
  end

  defp validate_kind(kind) do
    if Budget.valid_id?(kind, 128), do: :ok, else: {:error, {:invalid_kind, kind}}
  end

  defp validate_meta(meta) when is_map(meta), do: :ok
  defp validate_meta(other), do: {:error, {:invalid_meta, other}}
end
