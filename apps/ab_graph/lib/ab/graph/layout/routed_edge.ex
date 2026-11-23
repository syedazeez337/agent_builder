defmodule AB.Graph.Layout.RoutedEdge do
  @moduledoc """
  A graph edge with routed geometry, SVG path data and optional label placement.
  """

  alias AB.Graph.Geometry

  @enforce_keys [:id, :source, :target, :points, :path_d]
  defstruct [
    :id,
    :source,
    :target,
    :points,
    :path_d,
    label: nil,
    label_pos: nil,
    kind: nil,
    directed: true,
    reversed: false,
    meta: %{}
  ]

  @typedoc "A routed edge ready for rendering."
  @type t :: %__MODULE__{
          id: String.t(),
          source: String.t(),
          target: String.t(),
          points: [Geometry.point()],
          path_d: String.t(),
          label: String.t() | nil,
          label_pos: Geometry.point() | nil,
          kind: atom() | String.t() | nil,
          directed: boolean(),
          reversed: boolean(),
          meta: map()
        }
end
