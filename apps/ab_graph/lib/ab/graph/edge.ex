defmodule AB.Graph.Edge do
  @moduledoc """
  A directed or undirected edge between two nodes in an `AB.Graph`.
  """

  alias AB.Graph.Budget

  @enforce_keys [:id, :source, :target]
  defstruct [
    :id,
    :source,
    :target,
    label: nil,
    kind: nil,
    weight: 1.0,
    directed: true,
    meta: %{}
  ]

  @typedoc "A validated graph edge."
  @type t :: %__MODULE__{
          id: String.t(),
          source: String.t(),
          target: String.t(),
          label: String.t() | nil,
          kind: atom() | String.t() | nil,
          weight: float(),
          directed: boolean(),
          meta: map()
        }

  @typedoc "Edge validation failure reasons."
  @type validation_error ::
          {:invalid_edge_id, term()}
          | {:invalid_endpoint, :source | :target, term()}
          | {:invalid_label, term()}
          | {:budget_exceeded, :max_label_bytes, non_neg_integer(), pos_integer()}
          | {:invalid_kind, term()}
          | {:invalid_weight, term()}
          | {:invalid_directed, term()}
          | {:invalid_meta, term()}
          | {:invalid_attrs, term()}

  @doc """
  Builds and validates an edge between `source` and `target`.

  When `:id` is not provided in `attrs`, it defaults to `"\#{source}->\#{target}"`.
  Numeric values are validated against safe bounds before float conversion.
  """
  @spec new(String.t(), String.t(), keyword() | map()) ::
          {:ok, t()} | {:error, validation_error()}
  def new(source, target, attrs \\ []) do
    with {:ok, map} <- normalize_attrs(attrs),
         :ok <- validate_endpoint(:source, source),
         :ok <- validate_endpoint(:target, target),
         {:ok, id} <- resolve_id(source, target, Map.get(map, :id)),
         :ok <- validate_label(Map.get(map, :label), Budget.max_label_bytes()),
         :ok <- validate_kind(Map.get(map, :kind)),
         {:ok, weight} <- validate_weight(Map.get(map, :weight, 1.0)),
         :ok <- validate_directed(Map.get(map, :directed, true)),
         :ok <- validate_meta(Map.get(map, :meta, %{})) do
      {:ok,
       %__MODULE__{
         id: id,
         source: source,
         target: target,
         label: Map.get(map, :label),
         kind: Map.get(map, :kind),
         weight: weight,
         directed: Map.get(map, :directed, true),
         meta: Map.get(map, :meta, %{})
       }}
    end
  end

  @doc "Validates an edge struct against default or custom budgets."
  @spec validate(t(), Budget.t()) :: :ok | {:error, validation_error()}
  def validate(edge, budget \\ Budget.default())

  def validate(%__MODULE__{} = edge, %Budget{} = budget) do
    with :ok <- validate_id(edge.id, budget.max_id_bytes),
         :ok <- validate_endpoint(:source, edge.source, budget.max_id_bytes),
         :ok <- validate_endpoint(:target, edge.target, budget.max_id_bytes),
         :ok <- validate_label(edge.label, budget.max_label_bytes),
         :ok <- validate_kind(edge.kind),
         {:ok, _w} <- validate_weight(edge.weight),
         :ok <- validate_directed(edge.directed) do
      validate_meta(edge.meta)
    end
  end

  def validate(%__MODULE__{}, other), do: {:error, {:invalid_option, :budget, other}}
  def validate(other, _budget), do: {:error, {:invalid_edge, other}}

  defp normalize_attrs(attrs) when is_map(attrs), do: {:ok, attrs}

  defp normalize_attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      {:ok, Map.new(attrs)}
    else
      {:error, {:invalid_attrs, attrs}}
    end
  end

  defp normalize_attrs(other), do: {:error, {:invalid_attrs, other}}

  defp resolve_id(source, target, nil) do
    id = "#{source}->#{target}"
    with :ok <- validate_id(id), do: {:ok, id}
  end

  defp resolve_id(_source, _target, id) do
    with :ok <- validate_id(id), do: {:ok, id}
  end

  defp validate_id(id, max_bytes \\ Budget.max_id_bytes()) do
    if Budget.valid_id?(id, max_bytes), do: :ok, else: {:error, {:invalid_edge_id, id}}
  end

  defp validate_endpoint(which, value, max_bytes \\ Budget.max_id_bytes()) do
    if Budget.valid_id?(value, max_bytes) do
      :ok
    else
      {:error, {:invalid_endpoint, which, value}}
    end
  end

  defp validate_label(nil, _max_bytes), do: :ok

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

  defp validate_weight(value) do
    Budget.positive_float(value, Budget.max_edge_weight(), {:invalid_weight, value})
  end

  defp validate_directed(value) when is_boolean(value), do: :ok
  defp validate_directed(other), do: {:error, {:invalid_directed, other}}

  defp validate_meta(meta) when is_map(meta), do: :ok
  defp validate_meta(other), do: {:error, {:invalid_meta, other}}
end
