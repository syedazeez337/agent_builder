defmodule AB.Graph.RecheckRegressionsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Clustering
  alias AB.Graph.Geometry
  alias AB.Graph.Layout.Force
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Layout.RoutedEdge
  alias AB.Graph.Node
  alias AB.Graph.SVG
  alias AB.Graph.View

  defp parse_xml(svg), do: :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)

  defp one_node_result(node_overrides, edge \\ nil) do
    node =
      struct(
        %PositionedNode{id: "x", label: "X", x: 10.0, y: 10.0, width: 50.0, height: 30.0},
        node_overrides
      )

    %Result{
      layout: :layered,
      width: 100.0,
      height: 100.0,
      nodes: [node],
      edges: List.wrap(edge)
    }
  end

  describe "component links (finding 1)" do
    test "dot segments cannot escape the component route" do
      assert {:error, {:unsafe_href, _}} = Node.component_href(".")
      assert {:error, {:unsafe_href, _}} = Node.component_href("..")
      assert {:ok, "/components/..."} = Node.component_href("...")
      assert {:ok, "/components/.a"} = Node.component_href(".a")
    end

    test "the base route must be a clean absolute path" do
      assert {:error, {:unsafe_href, _}} = Node.component_href("a", "/x/../y")
      assert {:error, {:unsafe_href, _}} = Node.component_href("a", "/x/./y")
      assert {:error, {:unsafe_href, _}} = Node.component_href("a", "/x?y=1")
      assert {:error, {:unsafe_href, _}} = Node.component_href("a", "/x#frag")
      assert {:ok, "/explore/c/a"} = Node.component_href("a", "/explore/c/")
    end
  end

  describe "explorer toggles in :all mode (finding 12)" do
    test "toggling a node twice restores the exact prior visible and expanded sets" do
      {:ok, g} =
        Graph.from_spec(
          nodes: ["a", "b", "c", "d", "e"],
          edges: [{"a", "b"}, {"b", "c"}, {"c", "d"}, {"d", "e"}]
        )

      {:ok, view} = View.new(g)
      {:ok, collapsed} = View.toggle_node(view, "b")
      assert View.visible_node_ids(collapsed) == ["a", "b"]

      {:ok, restored} = View.toggle_node(collapsed, "b")
      assert View.visible_node_ids(restored) == View.visible_node_ids(view)
      assert restored.expanded_nodes == view.expanded_nodes
    end

    test "nested collapses unwind in reverse order" do
      {:ok, g} =
        Graph.from_spec(nodes: ["a", "b", "c", "d"], edges: [{"a", "b"}, {"b", "c"}, {"c", "d"}])

      {:ok, v0} = View.new(g)
      {:ok, v1} = View.collapse_node(v0, "c")
      {:ok, v2} = View.collapse_node(v1, "a")
      {:ok, v3} = View.expand_node(v2, "a")
      assert View.visible_node_ids(v3) == View.visible_node_ids(v1)
      {:ok, v4} = View.expand_node(v3, "c")
      assert View.visible_node_ids(v4) == View.visible_node_ids(v0)
    end
  end

  describe "SVG instance identity (finding 13, nit)" do
    test "default options give light and dark renders distinct root and marker ids" do
      {:ok, g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
      {:ok, light} = Graph.render_svg(g, :layered, theme: :light)
      {:ok, dark} = Graph.render_svg(g, :layered, theme: :dark)

      [_, light_id] = Regex.run(~r/<svg id="([^"]+)"/, light)
      [_, dark_id] = Regex.run(~r/<svg id="([^"]+)"/, dark)
      refute light_id == dark_id
      assert light =~ ~s{url(##{light_id}-arrow)}
      assert dark =~ ~s{url(##{dark_id}-arrow)}

      {:ok, again} = Graph.render_svg(g, :layered, theme: :light)
      assert again == light
    end

    test "identifier options reject a trailing newline" do
      {:ok, g} = Graph.from_spec(nodes: ["a"])
      {:ok, res} = Graph.layout(g, :layered)

      assert {:error, {:invalid_option, :id_prefix, "diagram\n"}} =
               SVG.render(res, id_prefix: "diagram\n")

      assert {:error, {:invalid_option, :class, "c\n"}} = SVG.render(res, class: "c\n")

      assert {:error, {:invalid_option, :font_family, "mono\n"}} =
               SVG.render(res, font_family: "mono\n")
    end
  end

  describe "custom result validation (finding 14, should-fix)" do
    test "kinds with XML-forbidden code points are rejected" do
      kind = "k" <> <<0xFFFE::utf8>>
      assert {:error, {:invalid_kind, ^kind}} = SVG.render(one_node_result(%{kind: kind}))

      cluster = %PositionedCluster{
        id: "c",
        label: "C",
        x: 0.0,
        y: 0.0,
        width: 10.0,
        height: 10.0,
        kind: :"bad\x01"
      }

      bad = %Result{layout: :layered, width: 10.0, height: 10.0, clusters: [cluster]}
      assert {:error, {:invalid_kind, _}} = SVG.render(bad)
    end

    test "path data with a vertical tab is rejected" do
      edge = %RoutedEdge{
        id: "e",
        source: "x",
        target: "x",
        points: [],
        path_d: "M 0 0\v L 1 1"
      }

      assert {:error, {:invalid_result, :path_d, _}} = SVG.render(one_node_result(%{}, edge))
    end

    test "non-map metadata, bad flags and oversized subtitles return tagged errors" do
      assert {:error, {:invalid_result, :meta, :nope}} =
               SVG.render(one_node_result(%{meta: :nope}))

      long = String.duplicate("s", Budget.max_label_bytes() + 1)

      assert {:error, {:budget_exceeded, :max_label_bytes, _, _}} =
               SVG.render(one_node_result(%{meta: %{subtitle: long}}))

      assert {:error, {:invalid_label, 5}} =
               SVG.render(one_node_result(%{meta: %{subtitle: 5}}))

      edge = %RoutedEdge{id: "e", source: "x", target: "x", points: [], path_d: "", reversed: 1}
      assert {:error, {:invalid_result, :reversed, 1}} = SVG.render(one_node_result(%{}, edge))
    end

    test "node subtitles share the label budget at construction" do
      long = String.duplicate("s", Budget.max_label_bytes() + 1)

      assert {:error, {:budget_exceeded, :max_label_bytes, _, _}} =
               Node.new("a", meta: %{subtitle: long})

      assert {:error, {:invalid_label, 5}} = Node.new("a", meta: %{subtitle: 5})
    end
  end

  describe "effective work limits (should-fix)" do
    test "max_iterations caps the automatic force iteration count" do
      {:ok, g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
      {:ok, res} = Graph.layout(g, :force, max_iterations: 1)
      assert res.meta.iterations == 1
    end

    test "a top-level limit never loosens a stricter nested budget" do
      assert {:ok, %Budget{max_dummy_nodes: 0, max_nodes: 5}} =
               Budget.from_opts(budget: [max_dummy_nodes: 0], max_dummy_nodes: 100, max_nodes: 5)

      {:ok, g} =
        Graph.from_spec(
          nodes: ["a", "b", "c", "d", "e"],
          edges: [{"a", "b"}, {"b", "c"}, {"c", "d"}, {"d", "e"}, {"a", "e"}]
        )

      {:ok, res} =
        Graph.layout(g, :layered,
          budget: [max_dummy_nodes: 0],
          max_dummy_nodes: 6_000,
          edge_routing: :polyline
        )

      shortcut = Enum.find(res.edges, &(&1.id == "a->e"))
      assert length(shortcut.points) <= 4
    end

    test "a denied long edge gets a constant number of fallback waypoints" do
      n = 40
      ids = for i <- 1..n, do: "n#{String.pad_leading(Integer.to_string(i), 2, "0")}"
      chain = Enum.zip(ids, tl(ids))
      {:ok, g} = Graph.from_spec(nodes: ids, edges: [{hd(ids), List.last(ids)} | chain])

      {:ok, res} = Graph.layout(g, :layered, max_dummy_nodes: 0, edge_routing: :polyline)
      long = Enum.find(res.edges, &(&1.source == hd(ids) and &1.target == List.last(ids)))
      assert length(long.points) <= 4
    end

    test "the SVG byte ceiling stops rendering early instead of building the document" do
      nodes = for i <- 1..2_000, do: {"n#{i}", weight: i}
      {:ok, g} = Graph.from_spec(nodes: nodes)
      {:ok, res} = Graph.layout(g, :treemap)

      assert {:error, {:budget_exceeded, :max_svg_bytes, seen, 4_000}} =
               SVG.render(res, max_svg_bytes: 4_000)

      # Only the chunk that crossed the ceiling is counted beyond it.
      assert seen < 4_000 + 8_000
    end
  end

  describe "producer and consumer limits agree (should-fix)" do
    test "collapsing heavy nodes yields a summary within the node weight cap" do
      {:ok, g} =
        Graph.from_spec(
          clusters: ["c"],
          nodes: [
            {"a", weight: 600_000_000, cluster: "c"},
            {"b", weight: 600_000_000, cluster: "c"}
          ]
        )

      {:ok, view} = View.new(g, collapsed_clusters: ["c"])
      projected = View.to_graph(view)
      assert :ok = Graph.validate(projected)
      [summary] = Map.values(projected.nodes)
      assert summary.weight == Budget.max_weight()
      assert {:ok, _} = Graph.layout(projected, :treemap)
    end

    test "summary and aggregate ids and labels stay within the id and label budgets" do
      long_cid = String.duplicate("c", Budget.max_id_bytes())
      long_label = String.duplicate("L", Budget.max_label_bytes())
      long_node = String.duplicate("n", Budget.max_id_bytes())

      {:ok, g} =
        Graph.from_spec(
          clusters: [{long_cid, label: long_label}],
          nodes: [{"a", cluster: long_cid}, {"b", cluster: long_cid}, long_node],
          edges: [{"a", long_node, id: "e1"}, {long_node, "b", id: "e2"}]
        )

      {:ok, view} = View.new(g, collapsed_clusters: [long_cid])
      projected = View.to_graph(view)
      assert :ok = Graph.validate(projected)
      assert {:ok, _} = Graph.render_svg(projected, :layered)
    end

    test "two maximal-width nodes lay out and render" do
      {:ok, g} = Graph.from_spec(nodes: [{"a", width: 600_000}, {"b", width: 600_000}])
      assert {:ok, res} = Graph.layout(g, :layered)
      assert res.width > Budget.max_coordinate()
      assert {:ok, svg} = SVG.render(res)
      assert {_doc, []} = parse_xml(svg)
    end

    test "layouts beyond the canvas limit return a tagged budget error" do
      nodes = for i <- 1..1_100, do: {"n#{i}", width: 1_000_000}
      {:ok, g} = Graph.from_spec(nodes: nodes)

      assert {:error, {:budget_exceeded, :max_canvas, _, _}} =
               Graph.layout(g, :layered, node_sep: 1)
    end
  end

  describe "nested visibility" do
    test "toggling an expanded subset parent restores its nested expansion" do
      {:ok, graph} = Graph.from_spec(nodes: ["a", "b", "c"], edges: [{"a", "b"}, {"b", "c"}])
      {:ok, view} = View.new(graph, visible: ["a"])
      {:ok, view} = View.expand_node(view, "a", direction: :out)
      {:ok, view} = View.expand_node(view, "b", direction: :out)

      assert {:ok, collapsed} = View.toggle_node(view, "a", depth: 2)
      assert View.visible_node_ids(collapsed) == ["a"]
      assert collapsed.expanded_nodes == MapSet.new()

      assert {:ok, restored} = View.toggle_node(collapsed, "a", depth: 2)
      assert View.visible_node_ids(restored) == ["a", "b", "c"]
      assert restored.expanded_nodes == view.expanded_nodes
      assert restored.expansions == view.expansions
    end

    test "restoring an all-mode parent at depth two respects a prior collapse" do
      {:ok, graph} = Graph.from_spec(nodes: ["a", "b", "c"], edges: [{"a", "b"}, {"b", "c"}])
      {:ok, view} = View.new(graph)
      {:ok, view} = View.collapse_node(view, "b")
      {:ok, collapsed} = View.toggle_node(view, "a", depth: 2)
      assert View.visible_node_ids(collapsed) == ["a"]

      {:ok, restored} = View.toggle_node(collapsed, "a", depth: 2)
      assert View.visible_node_ids(restored) == ["a", "b"]
      assert restored.expanded_nodes == view.expanded_nodes
      assert restored.collapse_log == view.collapse_log
    end
  end

  test "improper graph spec lists return field-specific errors" do
    input = ["a" | :bad]
    assert {:error, {:invalid_nodes_spec, ^input}} = Graph.from_spec(nodes: input)
    assert {:error, {:invalid_edges_spec, ^input}} = Graph.from_spec(edges: input)
    assert {:error, {:invalid_clusters_spec, ^input}} = Graph.from_spec(clusters: input)
  end

  test "rooted and unresolved parent paths remain distinct directory clusters" do
    assert Clustering.directory_segments("../src/a.ex") == ["..", "src"]
    assert Clustering.directory_segments("/src/a.ex") == ["/", "src"]
    assert Clustering.directory_segments("src/a.ex") == ["src"]
    assert Clustering.directory_segments("../../src/a.ex") == ["..", "..", "src"]
    assert Clustering.directory_segments("/../src/a.ex") == ["/", "src"]
    assert Clustering.directory_segments("\\..\\src\\a.ex") == ["/", "src"]

    {:ok, graph} =
      Graph.from_spec(
        nodes: [
          {"parent", meta: %{path: "../src/a.ex"}},
          {"root", meta: %{path: "/src/a.ex"}},
          {"relative", meta: %{path: "src/a.ex"}}
        ]
      )

    for nested <- [true, false] do
      assert {:ok, grouped} = Graph.cluster_by(graph, :directory, nested: nested)
      assert grouped.nodes["parent"].cluster == "dir:../src"
      assert grouped.nodes["root"].cluster == "dir:/src"
      assert grouped.nodes["relative"].cluster == "dir:src"

      if nested do
        assert grouped.clusters["dir:/src"].parent == "dir:/"
      end
    end
  end

  test "parallel edges that differ only by metadata keep their IDs and SVG identity" do
    edges = [{"a", "b", meta: %{origin: 1}}, {"a", "b", meta: %{origin: 2}}]
    {:ok, graph} = Graph.from_spec(nodes: ["a", "b"], edges: edges)
    {:ok, reversed} = Graph.from_spec(nodes: ["a", "b"], edges: Enum.reverse(edges))

    assert graph.edges == reversed.edges
    assert MapSet.new(Map.keys(graph.edges)) == MapSet.new(["a->b", "a->b#2"])
    assert {:ok, svg} = Graph.render_svg(graph, :layered)
    assert {:ok, ^svg} = Graph.render_svg(reversed, :layered)
  end

  test "polyline midpoint uses the remaining distance on the final segment" do
    assert {{3.0, 3.0}, {-1.0, +0.0}} = Geometry.polyline_midpoint([{0, 0}, {3, 0}, {3, 9}])
  end

  test "a force view can warm start from a layered canvas wider than the seed limit" do
    {:ok, graph} =
      Graph.from_spec(nodes: for(id <- ["a", "b", "c"], do: {id, width: 600_000}))

    {:ok, view} = View.new(graph)
    assert {:ok, _, layered} = View.layout(view, :layered)
    assert {x, _y} = layered.pinned_positions["c"]
    assert x > Budget.max_coordinate()
    assert {:ok, %Result{layout: :force}, _} = View.layout(layered, :force)
  end

  test "Barnes-Hut excludes self only in the leaf selected by the split" do
    others = [
      {"west", 0.0, 2.0},
      {"east", 4095.0, 0.0} | for(i <- 1..33, do: {"p#{i}", 0.5, 0.5})
    ]

    exactly_on_split = [{"target", 1.0, 0.5} | others]
    right_of_split = [{"target", 1.0 + 1.0e-9, 0.5} | others]
    {exact_x, _} = Force.repulsion_forces(exactly_on_split, 1.0, :exact, 0.5)["target"]
    {split_x, _} = Force.repulsion_forces(exactly_on_split, 1.0, :barnes_hut, 0.5)["target"]
    {right_x, _} = Force.repulsion_forces(right_of_split, 1.0, :barnes_hut, 0.5)["target"]

    assert_in_delta split_x, exact_x, 1.0e-5
    assert_in_delta split_x, right_x, 1.0e-5
  end

  test "SVG rejects incomplete commands and accepts complete routed paths" do
    edge = %RoutedEdge{id: "e", source: "x", target: "x", points: [], path_d: ""}

    for path <- ["M 0 0 C 1 1", "L 1 1", "M 0 0 Q 1 2", "M 0 0 L - 1", "M 0 0 L 1 2 3"] do
      assert {:error, {:invalid_result, :path_d, ^path}} =
               SVG.render(one_node_result(%{}, %{edge | path_d: path}))
    end

    path = "M 0 0 C 1 1 2 2 3 3 Q 4 4 5 5 L 0 0 1 1"
    assert {:ok, svg} = SVG.render(one_node_result(%{}, %{edge | path_d: path}))
    assert svg =~ path
  end

  test "SVG enforces node, edge and cluster budgets at its own boundary" do
    {:ok, graph} =
      Graph.from_spec(
        clusters: ["c1", "c2"],
        nodes: [{"a", cluster: "c1"}, {"b", cluster: "c2"}],
        edges: [{"a", "b"}, {"b", "a"}]
      )

    assert {:ok, result} = Graph.layout(graph, :layered)
    assert {:ok, _} = SVG.render(result, max_nodes: 2, max_edges: 2, max_clusters: 2)
    assert {:error, {:budget_exceeded, :max_nodes, 2, 1}} = SVG.render(result, max_nodes: 1)
    assert {:error, {:budget_exceeded, :max_edges, 2, 1}} = SVG.render(result, max_edges: 1)
    assert {:error, {:budget_exceeded, :max_clusters, 2, 1}} = SVG.render(result, max_clusters: 1)
  end

  test "both layered and tidy tree return a budget error for oversized positioned nodes" do
    nodes = for i <- 1..2_001, do: {"n#{i}", width: 1_000_000}
    {:ok, graph} = Graph.from_spec(nodes: nodes)
    limit = Budget.max_canvas()

    for engine <- [:layered, :tidy_tree] do
      assert {:error, {:budget_exceeded, :max_canvas, actual, ^limit}} =
               Graph.layout(graph, engine)

      assert abs(actual) > limit
    end
  end
end
