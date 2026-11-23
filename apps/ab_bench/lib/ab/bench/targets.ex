defmodule AB.Bench.Targets do
  @moduledoc "Versioned workload sizes, limits and accuracy thresholds for the explorer benchmark."

  @type index :: %{files: pos_integer(), target_ms: pos_integer()}
  @type file_open :: %{lines: pos_integer(), target_ms: pos_integer()}
  @type graph :: %{
          nodes: pos_integer(),
          target_ms: pos_integer(),
          engines: [AB.Graph.Layout.engine()]
        }
  @type t :: %{
          index: index(),
          open_file: file_open(),
          render_graph: graph(),
          accuracy: %{precision: float(), recall: float(), incremental_matches_rebuild: boolean()}
        }

  @doc "Returns the input sizes and inclusive pass limits. Timings are wall-clock milliseconds."
  @spec all() :: t()
  def all do
    %{
      index: %{files: 2_000, target_ms: 15_000},
      open_file: %{lines: 10_000, target_ms: 250},
      render_graph: %{
        nodes: 2_000,
        target_ms: 5_000,
        engines: [:layered, :tidy_tree, :force, :treemap]
      },
      accuracy: %{precision: 1.0, recall: 1.0, incremental_matches_rebuild: true}
    }
  end
end
