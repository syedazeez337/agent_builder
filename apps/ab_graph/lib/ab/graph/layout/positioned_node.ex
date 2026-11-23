defmodule AB.Graph.Layout.PositionedNode do
  @moduledoc """
  A graph node with computed 2D geometry from a layout engine.
  """

  @enforce_keys [:id, :label, :x, :y, :width, :height]
  defstruct [
    :id,
    :label,
    :x,
    :y,
    :width,
    :height,
    kind: nil,
    cluster: nil,
    weight: 1.0,
    churn: nil,
    heat: nil,
    href: nil,
    meta: %{}
  ]

  @typedoc "A laid-out node rectangle and display attributes."
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          x: float(),
          y: float(),
          width: float(),
          height: float(),
          kind: atom() | String.t() | nil,
          cluster: String.t() | nil,
          weight: float(),
          churn: float() | nil,
          heat: float() | nil,
          href: String.t() | nil,
          meta: map()
        }

  @doc "Returns the node bounds as a plain rectangle map."
  @spec rect(t()) :: AB.Graph.Geometry.rect() | {:error, term()}
  def rect(%__MODULE__{x: x, y: y, width: width, height: height}) do
    %{x: x, y: y, width: width, height: height}
  end

  def rect(other), do: {:error, {:invalid_argument, :rect, other}}
end
