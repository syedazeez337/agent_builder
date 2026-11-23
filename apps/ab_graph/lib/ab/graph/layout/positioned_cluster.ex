defmodule AB.Graph.Layout.PositionedCluster do
  @moduledoc """
  A laid-out cluster rectangle enclosing member nodes and child clusters.
  """

  @enforce_keys [:id, :label, :x, :y, :width, :height]
  defstruct [
    :id,
    :label,
    :x,
    :y,
    :width,
    :height,
    parent: nil,
    kind: nil,
    depth: 0,
    meta: %{}
  ]

  @typedoc "A laid-out cluster box."
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          x: float(),
          y: float(),
          width: float(),
          height: float(),
          parent: String.t() | nil,
          kind: atom() | String.t() | nil,
          depth: non_neg_integer(),
          meta: map()
        }

  @doc "Returns the cluster bounds as a plain rectangle map."
  @spec rect(t()) :: AB.Graph.Geometry.rect() | {:error, term()}
  def rect(%__MODULE__{x: x, y: y, width: width, height: height}) do
    %{x: x, y: y, width: width, height: height}
  end

  def rect(other), do: {:error, {:invalid_argument, :rect, other}}
end
