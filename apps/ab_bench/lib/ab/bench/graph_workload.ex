defmodule AB.Bench.GraphWorkload do
  @moduledoc false

  alias AB.Graph
  alias AB.Graph.View

  @spec build(AB.Graph.Layout.engine(), pos_integer()) :: {:ok, Graph.t()} | {:error, term()}
  def build(:layered, count) do
    nodes =
      for i <- 1..count do
        {id(i),
         label: "Mod#{i}", width: 80, height: 28, meta: %{app: "app_#{rem(i - 1, 20) + 1}"}}
      end

    forward = for i <- 1..(count - 200)//1, do: {id(i), id(i + 200)}
    diagonal = for i <- 1..(count - 201)//1, rem(i, 4) == 0, do: {id(i), id(i + 201)}
    back = for i <- 201..count//1, rem(i, 100) == 0, do: {id(i), id(i - 200)}

    with {:ok, graph} <- Graph.from_spec(nodes: nodes, edges: forward ++ diagonal ++ back) do
      Graph.cluster_by(graph, :app)
    end
  end

  def build(engine, count) when engine in [:tidy_tree, :force] do
    nodes = for i <- 1..count, do: {id(i), label: "Proc#{i}", width: 72, height: 26}
    edges = for i <- 2..count//1, do: {id(max(div(i + 2, 4), 1)), id(i)}
    Graph.from_spec(nodes: nodes, edges: edges)
  end

  def build(:treemap, count) do
    nodes =
      for i <- 1..count do
        app = "app_#{rem(i - 1, 20) + 1}"
        dir = "dir_#{rem(i - 1, 5) + 1}"

        %{
          id: id(i),
          label: "mod_#{i}.ex",
          weight: rem(i * 17, 100) + 1,
          churn: rem(i * 13, 30),
          meta: %{path: "apps/#{app}/lib/#{dir}/mod_#{i}.ex"}
        }
      end

    with {:ok, graph} <- Graph.from_spec(nodes: nodes) do
      Graph.cluster_by(graph, :directory, nested: true)
    end
  end

  @spec render(Graph.t(), AB.Graph.Layout.engine()) ::
          {:ok, {non_neg_integer(), binary()}} | {:error, term()}
  def render(graph, engine) do
    with {:ok, graph} <- project(graph, engine),
         {:ok, result} <- Graph.layout(graph, engine),
         {:ok, svg} <- Graph.to_svg(result) do
      {:ok, {length(result.nodes), svg}}
    else
      {:error, _} -> {:error, :graph_render_failed}
    end
  end

  defp project(graph, :layered) do
    with {:ok, view} <- View.new(graph), do: {:ok, View.to_graph(view)}
  end

  defp project(graph, _engine), do: {:ok, graph}

  defp id(i), do: "n" <> String.pad_leading(Integer.to_string(i), 4, "0")
end
