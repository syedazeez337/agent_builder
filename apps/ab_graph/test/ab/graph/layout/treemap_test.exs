defmodule AB.Graph.Layout.TreemapTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Layout.Result

  test "allocates area proportionally to weight with no overlaps in a flat treemap" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [
          {"a", weight: 60, churn: 10},
          {"b", weight: 30, churn: 5},
          {"c", weight: 10, churn: 0}
        ]
      )

    {:ok, result} = Graph.layout(g, :treemap, width: 1000, height: 500, padding: 0)
    assert result.layout == :treemap
    assert result.edges == []

    total_area = 1000.0 * 500.0
    nmap = Result.node_map(result)

    assert_in_delta nmap["a"].width * nmap["a"].height, total_area * 0.6, 1.0
    assert_in_delta nmap["b"].width * nmap["b"].height, total_area * 0.3, 1.0
    assert_in_delta nmap["c"].width * nmap["c"].height, total_area * 0.1, 1.0

    assert_in_delta nmap["a"].heat, 1.0, 0.001
    assert_in_delta nmap["b"].heat, 0.5, 0.001
    assert_in_delta nmap["c"].heat, 0.0, 0.001

    for x <- result.nodes, y <- result.nodes, x.id < y.id do
      separated? =
        x.x + x.width <= y.x + 0.01 or
          y.x + y.width <= x.x + 0.01 or
          x.y + x.height <= y.y + 0.01 or
          y.y + y.height <= x.y + 0.01

      assert separated?, "tiles #{x.id} and #{y.id} overlap"
    end
  end

  test "preserves tiny positive weight proportions and respects zero header_height" do
    {:ok, tiny} =
      Graph.from_spec(
        nodes: [
          {"a", weight: 1.0e-10},
          {"b", weight: 2.0e-10}
        ]
      )

    {:ok, res} = Graph.layout(tiny, :treemap, width: 300, height: 100, padding: 0)
    nmap = Result.node_map(res)
    area_a = nmap["a"].width * nmap["a"].height
    area_b = nmap["b"].width * nmap["b"].height
    assert_in_delta area_a, 10_000.0, 1.0
    assert_in_delta area_b, 20_000.0, 1.0

    {:ok, nested} =
      Graph.from_spec(
        clusters: [{"c1", label: "Small"}],
        nodes: [{"a", cluster: "c1", weight: 10}]
      )

    no_hdr_opts = [
      width: 100,
      height: 24,
      padding: 0,
      inner_padding: 0,
      header_height: 0
    ]

    {:ok, no_hdr} = Graph.layout(nested, :treemap, no_hdr_opts)

    [tile] = no_hdr.nodes
    assert_in_delta tile.y, 0.0, 0.01
    assert_in_delta tile.height, 24.0, 0.01
  end

  test "nests child clusters and nodes strictly inside parent cluster rectangles" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [
          {"a", weight: 50, churn: 8, meta: %{path: "apps/core/lib/a.ex"}},
          {"b", weight: 30, churn: 2, meta: %{path: "apps/core/lib/b.ex"}},
          {"c", weight: 20, churn: 4, meta: %{path: "apps/ui/web/c.ex"}}
        ]
      )

    {:ok, g} = Graph.cluster_by(g, :directory, nested: true)
    {:ok, result} = Graph.layout(g, :treemap, width: 800, height: 600)

    cmap = Result.cluster_map(result)
    nmap = Result.node_map(result)

    for node <- result.nodes do
      parent = cmap[node.cluster]
      assert parent != nil
      assert node.x >= parent.x - 0.01
      assert node.y >= parent.y - 0.01
      assert node.x + node.width <= parent.x + parent.width + 0.01
      assert node.y + node.height <= parent.y + parent.height + 0.01
    end

    for cluster <- result.clusters, cluster.parent != nil do
      parent = cmap[cluster.parent]
      assert cluster.x >= parent.x - 0.01
      assert cluster.y >= parent.y - 0.01
      assert cluster.x + cluster.width <= parent.x + parent.width + 0.01
      assert cluster.y + cluster.height <= parent.y + parent.height + 0.01
    end

    assert nmap["a"].width > 0.0
    assert nmap["a"].height > 0.0
  end

  test "handles zero weights, custom metric keys, extreme values and depth budgets" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [
          {"a", weight: 0, meta: %{loc: 100, commits: 12}},
          {"b", weight: 0, meta: %{loc: 0, commits: 0}}
        ]
      )

    {:ok, zero_res} = Graph.layout(g, :treemap)
    assert length(zero_res.nodes) == 2

    {:ok, custom_res} = Graph.layout(g, :treemap, size_key: :loc, heat_key: :commits)
    nmap = Result.node_map(custom_res)
    assert nmap["a"].width > 0.0
    assert nmap["b"].width == 0.0
    assert nmap["a"].heat == 1.0

    huge = Integer.pow(10, 400)
    {:ok, bad_meta} = Graph.from_spec(nodes: [{"x", meta: %{loc: -5}}])
    {:ok, huge_meta} = Graph.from_spec(nodes: [{"x", meta: %{loc: huge}}])
    {:ok, bad_churn} = Graph.from_spec(nodes: [{"x", meta: %{commits: -1}}])

    assert {:error, {:invalid_weight, "x", -5}} =
             Graph.layout(bad_meta, :treemap, size_key: :loc)

    assert {:error, {:invalid_weight, "x", ^huge}} =
             Graph.layout(huge_meta, :treemap, size_key: :loc)

    assert {:error, {:invalid_churn, "x", -1}} =
             Graph.layout(bad_churn, :treemap, heat_key: :commits)

    assert {:error, {:invalid_option, :width, 0}} = Graph.layout(g, :treemap, width: 0)
  end
end
