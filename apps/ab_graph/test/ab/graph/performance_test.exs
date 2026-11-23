defmodule AB.Graph.PerformanceTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.SVG
  alias AB.Graph.View

  @node_count 2_000
  # Provisional ceiling until issue #20 (rung 19) defines cross-OS benchmark
  # targets for 2,000-node layouts. Covers combined layout + SVG rendering (and
  # view projection for layered).
  @provisional_max_combined_ms 10_000

  defp node_id(i), do: "n" <> String.pad_leading(Integer.to_string(i), 4, "0")

  defp build_layered_graph(n) do
    nodes =
      for i <- 1..n//1 do
        app = "app_#{rem(i - 1, 20) + 1}"
        {node_id(i), label: "Mod#{i}", width: 80, height: 28, meta: %{app: app}}
      end

    fwd =
      for i <- 1..(n - 200)//1 do
        {node_id(i), node_id(i + 200)}
      end

    diag =
      for i <- 1..(n - 201)//1, rem(i, 4) == 0 do
        {node_id(i), node_id(i + 201)}
      end

    back =
      for i <- 201..n//1, rem(i, 100) == 0 do
        {node_id(i), node_id(i - 200)}
      end

    {:ok, g} = Graph.from_spec(nodes: nodes, edges: fwd ++ diag ++ back)
    {:ok, g} = Graph.cluster_by(g, :app)
    g
  end

  defp build_tree_graph(n) do
    nodes =
      for i <- 1..n//1 do
        {node_id(i), label: "Proc#{i}", width: 72, height: 26}
      end

    edges =
      for i <- 2..n//1 do
        parent = div(i + 2, 4)
        parent_idx = max(parent, 1)
        {node_id(parent_idx), node_id(i)}
      end

    {:ok, g} = Graph.from_spec(nodes: nodes, edges: edges)
    g
  end

  defp build_treemap_graph(n) do
    nodes =
      for i <- 1..n//1 do
        app = "app_#{rem(i - 1, 20) + 1}"
        dir = "dir_#{rem(i - 1, 5) + 1}"
        path = "apps/#{app}/lib/#{dir}/mod_#{i}.ex"

        %{
          id: node_id(i),
          label: "mod_#{i}.ex",
          weight: rem(i * 17, 100) + 1,
          churn: rem(i * 13, 30),
          meta: %{path: path}
        }
      end

    {:ok, g} = Graph.from_spec(nodes: nodes)
    {:ok, g} = Graph.cluster_by(g, :directory, nested: true)
    g
  end

  test "projects, lays out and renders a 2,000-node layered call graph within budget" do
    graph = build_layered_graph(@node_count)

    {elapsed_us, {:ok, result, svg}} =
      :timer.tc(fn ->
        {:ok, view} = View.new(graph)
        projected = View.to_graph(view)
        {:ok, res} = Graph.layout(projected, :layered)
        {:ok, svg} = SVG.render(res)
        {:ok, res, svg}
      end)

    assert length(result.nodes) == @node_count
    assert result.width > 0.0
    assert result.height > 0.0
    assert String.starts_with?(svg, "<svg ")
    assert String.ends_with?(svg, "</svg>\n")
    assert div(elapsed_us, 1_000) < @provisional_max_combined_ms
  end

  test "lays out and renders a 2,000-node tidy supervision tree within budget" do
    graph = build_tree_graph(@node_count)

    {elapsed_us, {:ok, result, svg}} =
      :timer.tc(fn ->
        {:ok, res} = Graph.layout(graph, :tidy_tree)
        {:ok, svg} = SVG.render(res)
        {:ok, res, svg}
      end)

    assert length(result.nodes) == @node_count
    assert length(result.edges) == @node_count - 1
    assert String.starts_with?(svg, "<svg ")
    assert div(elapsed_us, 1_000) < @provisional_max_combined_ms
  end

  test "lays out and renders a 2,000-node force-directed graph via Barnes-Hut within budget" do
    graph = build_tree_graph(@node_count)

    {elapsed_us, {:ok, result, svg}} =
      :timer.tc(fn ->
        {:ok, res} = Graph.layout(graph, :force)
        {:ok, svg} = SVG.render(res)
        {:ok, res, svg}
      end)

    assert result.meta.method == :barnes_hut
    assert length(result.nodes) == @node_count
    assert String.starts_with?(svg, "<svg ")
    assert div(elapsed_us, 1_000) < @provisional_max_combined_ms
  end

  test "lays out and renders a 2,000-node nested squarified treemap within budget" do
    graph = build_treemap_graph(@node_count)

    {elapsed_us, {:ok, result, svg}} =
      :timer.tc(fn ->
        {:ok, res} = Graph.layout(graph, :treemap)
        {:ok, svg} = SVG.render(res)
        {:ok, res, svg}
      end)

    assert length(result.nodes) == @node_count
    assert length(result.clusters) > 20
    assert String.starts_with?(svg, "<svg ")
    assert div(elapsed_us, 1_000) < @provisional_max_combined_ms
  end
end
