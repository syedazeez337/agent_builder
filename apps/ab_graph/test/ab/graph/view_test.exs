defmodule AB.Graph.ViewTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.View

  defp sample_graph do
    {:ok, g} =
      Graph.from_spec(
        clusters: [
          {"c_core", label: "Core"},
          {"c_sub", label: "Sub", parent: "c_core"},
          {"c_ui", label: "UI"}
        ],
        nodes: [
          {"a", cluster: "c_core", weight: 10, churn: 2},
          {"b", cluster: "c_sub", weight: 20, churn: 7},
          {"c", cluster: "c_sub", weight: 5, churn: 1},
          {"d", cluster: "c_ui", weight: 15, churn: 3},
          {"e", cluster: "c_ui", weight: 8, churn: 0}
        ],
        edges: [
          {"a", "b"},
          {"b", "c"},
          {"b", "d"},
          {"c", "d"},
          {"d", "e"}
        ]
      )

    g
  end

  test "expands and collapses nodes incrementally while preserving base nodes and toggle symmetry" do
    g = sample_graph()
    {:ok, view} = View.new(g, visible: ["a"])
    assert View.visible_node_ids(view) == ["a"]

    projected0 = View.to_graph(view)
    {:ok, a0} = Graph.get_node(projected0, "a")
    assert a0.meta.hidden_neighbors == 1

    {:ok, view} = View.expand_node(view, "a", direction: :out, depth: 1)
    assert View.visible_node_ids(view) == ["a", "b"]

    {:ok, view} = View.expand_node(view, "b", direction: :out, depth: 2)
    assert View.visible_node_ids(view) == ["a", "b", "c", "d", "e"]

    {:ok, view} = View.collapse_node(view, "b", direction: :out)
    assert View.visible_node_ids(view) == ["a", "b"]

    # Toggling b twice from a view containing only b restores exact ["b"].
    {:ok, pair_g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
    {:ok, v_b} = View.new(pair_g, visible: ["b"])
    {:ok, v_b1} = View.toggle_node(v_b, "b")
    assert View.visible_node_ids(v_b1) == ["a", "b"]
    {:ok, v_b2} = View.toggle_node(v_b1, "b")
    assert View.visible_node_ids(v_b2) == ["b"]

    # Explicitly initialized base nodes are never hidden when another node collapses.
    {:ok, v_ab} = View.new(pair_g, visible: ["a", "b"])
    {:ok, v_ab1} = View.collapse_node(v_ab, "a")
    assert View.visible_node_ids(v_ab1) == ["a", "b"]
  end

  test "collapses and expands clusters with summary nodes and aggregated edges" do
    g = sample_graph()
    {:ok, view} = View.new(g)
    {:ok, view} = View.collapse_cluster(view, "c_sub")

    projected = View.to_graph(view)
    assert :ok == Graph.validate(projected)
    assert Enum.map(Graph.nodes(projected), & &1.id) == ["a", "cluster:c_sub", "d", "e"]
    assert projected.meta.summary_nodes == %{"c_sub" => "cluster:c_sub"}

    {:ok, summary} = Graph.get_node(projected, "cluster:c_sub")
    assert summary.kind == :cluster_summary
    assert summary.label == "Sub (2)"
    assert summary.cluster == "c_core"
    assert summary.weight == 25.0
    assert summary.churn == 7.0
    assert summary.meta.collapsed_count == 2
    assert summary.meta.member_ids == ["b", "c"]

    agg =
      Enum.find(Graph.edges(projected), fn e ->
        e.source == "cluster:c_sub" and e.target == "d"
      end)

    assert agg != nil
    assert agg.kind == :aggregated
    assert agg.label == "2"
    assert agg.meta.aggregated_count == 2
    assert agg.meta.edge_ids == ["b->d", "c->d"]

    {:ok, nested_collapsed} = View.collapse_cluster(view, "c_core")
    nested_proj = View.to_graph(nested_collapsed)
    assert :ok == Graph.validate(nested_proj)
    assert Enum.map(Graph.nodes(nested_proj), & &1.id) == ["cluster:c_core", "d", "e"]

    {:ok, restored} = View.expand_cluster(nested_collapsed, "c_core")
    {:ok, restored} = View.expand_cluster(restored, "c_sub")
    restored_proj = View.to_graph(restored)
    assert length(Graph.nodes(restored_proj)) == 5
    assert length(Graph.edges(restored_proj)) == 5
  end

  test "prevents cluster collapse from overwriting colliding source node or edge IDs" do
    {:ok, g} =
      Graph.from_spec(
        clusters: [{"c1", label: "C1"}],
        nodes: [
          {"cluster:c1", label: "Real colliding node"},
          {"m1", cluster: "c1"},
          {"a->b", label: "Arrow node"},
          {"c", label: "C"},
          {"a", label: "A"},
          {"b->c", label: "Arrow node 2"}
        ],
        edges: [
          {"m1", "a->b"},
          {"m1", "b->c"},
          {"a->b", "c", id: "agg:cluster%3Ac1%232->a-%3Eb"}
        ]
      )

    {:ok, view} = View.new(g, collapsed_clusters: ["c1"])
    projected = View.to_graph(view)
    assert :ok == Graph.validate(projected)

    # Real node "cluster:c1" is preserved alongside the disambiguated summary node.
    assert {:ok, real} = Graph.get_node(projected, "cluster:c1")
    assert real.label == "Real colliding node"

    summary_id = projected.meta.summary_nodes["c1"]
    assert summary_id != "cluster:c1"
    assert {:ok, summary} = Graph.get_node(projected, summary_id)
    assert summary.kind == :cluster_summary

    # Direct colliding edge and both distinct aggregate edges are all preserved.
    assert {:ok, _direct} = Graph.get_edge(projected, "agg:cluster%3Ac1%232->a-%3Eb")
    assert length(Graph.edges(projected)) == 3
  end

  test "projects a 1,000-node chain in linear time" do
    nodes = for i <- 1..1_000, do: "n#{i}"
    edges = for i <- 1..999, do: {"n#{i}", "n#{i + 1}"}
    {:ok, chain} = Graph.from_spec(nodes: nodes, edges: edges)
    {:ok, view} = View.new(chain)

    {us, projected} = :timer.tc(fn -> View.to_graph(view) end)
    assert length(Graph.nodes(projected)) == 1_000
    assert div(us, 1_000) < 500
  end

  test "supports focus mode, expand_all and stabilized incremental layouts" do
    g = sample_graph()
    {:ok, view} = View.new(g, focus: "d", depth: 1)
    assert View.visible_node_ids(view) == ["b", "c", "d", "e"]

    {:ok, res1, view1} = View.layout(view, :force, iterations: 20)
    assert length(res1.nodes) == 4
    assert Map.has_key?(view1.pinned_positions, "d")

    {:ok, view2} = View.expand_node(view1, "b", direction: :in)
    {:ok, res2, view3} = View.layout(view2, :force, iterations: 20)
    assert length(res2.nodes) == 5
    assert Map.has_key?(view3.pinned_positions, "a")

    {:ok, focused} = View.focus(view3, "a", depth: 0)
    assert View.visible_node_ids(focused) == ["a"]

    expanded = View.expand_all(focused)
    assert View.visible_node_ids(expanded) == ["a", "b", "c", "d", "e"]
  end

  test "returns tagged errors on unknown nodes, clusters and bad options" do
    g = sample_graph()
    assert {:error, {:unknown_node, "nope"}} = View.new(g, visible: ["nope"])
    assert {:error, {:unknown_cluster, "nope"}} = View.new(g, collapsed_clusters: ["nope"])
    assert {:error, {:invalid_option, :depth, -1}} = View.new(g, focus: "a", depth: -1)
    assert {:error, {:invalid_option, :direction, :sideways}} = View.new(g, direction: :sideways)

    {:ok, view} = View.new(g)
    assert {:error, {:unknown_node, "ghost"}} = View.expand_node(view, "ghost")
    assert {:error, {:unknown_node, "ghost"}} = View.collapse_node(view, "ghost")
    assert {:error, {:unknown_cluster, "ghost"}} = View.collapse_cluster(view, "ghost")
  end
end
