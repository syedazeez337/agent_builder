defmodule AB.Graph.Layout.TidyTreeTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Layout.Result

  defp assert_no_overlaps(nodes) do
    for a <- nodes, b <- nodes, a.id < b.id do
      separated? =
        a.x + a.width <= b.x + 0.01 or
          b.x + b.width <= a.x + 0.01 or
          a.y + a.height <= b.y + 0.01 or
          b.y + b.height <= a.y + 0.01

      assert separated?, "nodes #{a.id} and #{b.id} overlap"
    end
  end

  test "centers parents over children and avoids overlaps on asymmetric variable-width trees" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [
          {"root", width: 100, height: 36},
          {"left", width: 80, height: 32},
          {"mid", width: 60, height: 32},
          {"right", width: 80, height: 32},
          {"l1", width: 110, height: 32},
          {"l2", width: 110, height: 32},
          {"l2_a", width: 140, height: 32},
          {"l2_b", width: 120, height: 32},
          {"r1", width: 110, height: 32},
          {"r2", width: 110, height: 32},
          {"r1_a", width: 120, height: 32},
          {"r1_b", width: 150, height: 32}
        ],
        edges: [
          {"root", "left"},
          {"root", "mid"},
          {"root", "right"},
          {"left", "l1"},
          {"left", "l2"},
          {"l2", "l2_a"},
          {"l2", "l2_b"},
          {"right", "r1"},
          {"right", "r2"},
          {"r1", "r1_a"},
          {"r1", "r1_b"}
        ]
      )

    {:ok, result} = Graph.layout(g, :tidy_tree)
    assert result.layout == :tidy_tree
    assert result.meta.roots == ["root"]
    assert result.meta.max_depth == 3
    assert_no_overlaps(result.nodes)

    nmap = Result.node_map(result)
    root_cx = nmap["root"].x + nmap["root"].width / 2.0
    left_cx = nmap["left"].x + nmap["left"].width / 2.0
    right_cx = nmap["right"].x + nmap["right"].width / 2.0
    assert_in_delta root_cx, (left_cx + right_cx) / 2.0, 0.05
    assert nmap["root"].y < nmap["left"].y
    assert nmap["left"].y < nmap["l1"].y
    assert nmap["l1"].y < nmap["l2_a"].y
  end

  test "enforces max_depth budget and handles deep chains iteratively when raised" do
    nodes = for i <- 1..600, do: {"c#{i}", width: 50, height: 24}
    edges = for i <- 1..599, do: {"c#{i}", "c#{i + 1}"}
    {:ok, chain} = Graph.from_spec(nodes: nodes, edges: edges)

    assert {:error, {:budget_exceeded, :max_depth, 599, 512}} =
             Graph.layout(chain, :tidy_tree)

    {:ok, deep} = Graph.layout(chain, :tidy_tree, max_depth: 1_000)
    assert length(deep.nodes) == 600
    assert deep.meta.max_depth == 599
  end

  test "lays out multi-root forests and all four directions without overlaps" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["app1", "sup1", "w1", "app2", "sup2", "w2"],
        edges: [
          {"app1", "sup1"},
          {"sup1", "w1"},
          {"app2", "sup2"},
          {"sup2", "w2"}
        ]
      )

    for dir <- [:top_to_bottom, :bottom_to_top, :left_to_right, :right_to_left] do
      {:ok, result} = Graph.layout(g, :tidy_tree, direction: dir)
      assert result.meta.roots == ["app1", "app2"]
      assert_no_overlaps(result.nodes)
    end

    {:ok, lr} = Graph.layout(g, :tidy_tree, direction: :left_to_right)
    nmap = Result.node_map(lr)
    assert nmap["app1"].x < nmap["sup1"].x
    assert nmap["sup1"].x < nmap["w1"].x
  end

  test "rejects cycles by default and supports spanning-tree fallback with bounded self-loops" do
    {:ok, cyclic} =
      Graph.from_spec(
        nodes: ["a", "b", "c"],
        edges: [{"a", "b"}, {"b", "c"}, {"c", "a"}]
      )

    assert {:error, {:cycle_detected, _}} = Graph.layout(cyclic, :tidy_tree)

    {:ok, fallback} = Graph.layout(cyclic, :tidy_tree, allow_cycles: true, root: "a")
    assert fallback.meta.roots == ["a"]
    assert length(fallback.nodes) == 3
    assert length(fallback.edges) == 3
    assert_no_overlaps(fallback.nodes)

    {:ok, self_loop} = Graph.from_spec(nodes: ["a"], edges: [{"a", "a", label: "self"}])
    assert {:error, {:cycle_detected, ["a"]}} = Graph.layout(self_loop, :tidy_tree)

    {:ok, loop_res} = Graph.layout(self_loop, :tidy_tree, allow_cycles: true)
    [edge] = loop_res.edges
    {lx, ly} = edge.label_pos
    assert lx <= loop_res.width
    assert ly <= loop_res.height
  end

  test "enforces strict single-parent mode when allow_dag is false" do
    {:ok, dag} =
      Graph.from_spec(
        nodes: ["a", "b", "c", "d"],
        edges: [{"a", "b"}, {"a", "c"}, {"b", "d"}, {"c", "d"}]
      )

    assert {:error, {:multiple_parents, "d"}} = Graph.layout(dag, :tidy_tree, allow_dag: false)
    assert {:ok, res} = Graph.layout(dag, :tidy_tree, allow_dag: true)
    assert_no_overlaps(res.nodes)
    assert length(res.edges) == 4
  end

  test "rejects unknown explicit root and malformed options" do
    {:ok, g} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b"}])
    assert {:error, {:unknown_root, "missing"}} = Graph.layout(g, :tidy_tree, root: "missing")

    assert {:error, {:invalid_option, :level_sep, -1}} =
             Graph.layout(g, :tidy_tree, level_sep: -1)

    assert {:error, {:invalid_option, :allow_cycles, "yes"}} =
             Graph.layout(g, :tidy_tree, allow_cycles: "yes")
  end
end
