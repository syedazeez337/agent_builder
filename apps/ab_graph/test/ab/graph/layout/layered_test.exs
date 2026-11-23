defmodule AB.Graph.Layout.LayeredTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Layout.Result

  defp assert_no_node_overlaps(nodes) do
    pairs =
      for a <- nodes, b <- nodes, a.id < b.id do
        {a, b}
      end

    for {a, b} <- pairs do
      separated? =
        a.x + a.width <= b.x + 0.01 or
          b.x + b.width <= a.x + 0.01 or
          a.y + a.height <= b.y + 0.01 or
          b.y + b.height <= a.y + 0.01

      assert separated?,
             "nodes #{a.id} and #{b.id} overlap: " <>
               "(#{a.x}, #{a.y}, #{a.width}x#{a.height}) vs " <>
               "(#{b.x}, #{b.y}, #{b.width}x#{b.height})"
    end
  end

  test "lays out a DAG strictly along the chosen direction with no overlaps" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["a", "b", "c", "d", "e"],
        edges: [
          {"a", "b"},
          {"a", "c"},
          {"b", "d"},
          {"c", "d"},
          {"a", "e"},
          {"d", "e"}
        ]
      )

    {:ok, tb} = Graph.layout(g, :layered, direction: :top_to_bottom)
    assert tb.layout == :layered
    assert_no_node_overlaps(tb.nodes)
    nmap = Result.node_map(tb)
    assert nmap["a"].y < nmap["b"].y
    assert nmap["b"].y < nmap["d"].y
    assert nmap["d"].y < nmap["e"].y

    {:ok, bt} = Graph.layout(g, :layered, direction: :bottom_to_top)
    assert_no_node_overlaps(bt.nodes)
    bt_map = Result.node_map(bt)
    assert bt_map["a"].y > bt_map["e"].y

    {:ok, lr} = Graph.layout(g, :layered, direction: :left_to_right)
    assert_no_node_overlaps(lr.nodes)
    lr_map = Result.node_map(lr)
    assert lr_map["a"].x < lr_map["b"].x
    assert lr_map["d"].x < lr_map["e"].x

    {:ok, rl} = Graph.layout(g, :layered, direction: :right_to_left)
    assert_no_node_overlaps(rl.nodes)
    rl_map = Result.node_map(rl)
    assert rl_map["a"].x > rl_map["e"].x
  end

  test "crossing sweeps never worsen the initial crossing count" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["a1", "a2", "a3", "b1", "b2", "b3", "c1", "c2", "c3"],
        edges: [
          {"a1", "b2"},
          {"a1", "b3"},
          {"a2", "b1"},
          {"a3", "b1"},
          {"a3", "b2"},
          {"b1", "c3"},
          {"b2", "c1"},
          {"b3", "c1"},
          {"b3", "c2"}
        ]
      )

    {:ok, r0} = Graph.layout(g, :layered, crossing_sweeps: 0)
    {:ok, r4} = Graph.layout(g, :layered, crossing_sweeps: 4)
    assert r4.meta.crossings <= r0.meta.crossings
    assert_no_node_overlaps(r4.nodes)
  end

  test "routes dummy-denied long edges around intermediate nodes via side channels" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["a", "b", "c", "d"],
        edges: [{"a", "b"}, {"b", "c"}, {"c", "d"}, {"a", "d"}]
      )

    {:ok, result} = Graph.layout(g, :layered, max_dummy_nodes: 0, edge_routing: :polyline)
    nmap = Result.node_map(result)
    shortcut = Enum.find(result.edges, fn e -> e.id == "a->d" end)

    # Waypoints route strictly to the right of intermediate nodes b and c.
    interior = shortcut.points |> Enum.drop(1) |> Enum.drop(-1)
    assert length(interior) == 2

    for {wx, _wy} <- interior do
      assert wx > nmap["b"].x + nmap["b"].width
      assert wx > nmap["c"].x + nmap["c"].width
    end
  end

  test "dummy-denied shortcuts do not intersect a wide intermediate node" do
    {:ok, graph} =
      Graph.from_spec(
        nodes: [
          {"a", width: 64, height: 32},
          {"b", width: 1_000, height: 32},
          {"c", width: 64, height: 32}
        ],
        edges: [{"a", "b"}, {"b", "c"}, {"a", "c"}]
      )

    for style <- [:polyline, :bezier, :orthogonal] do
      assert {:ok, result} =
               Graph.layout(graph, :layered, max_dummy_nodes: 0, edge_routing: style)

      middle = Result.node_map(result)["b"]
      shortcut = Enum.find(result.edges, &(&1.id == "a->c"))

      # The rendered shortcut must follow the checked segments.
      refute shortcut.path_d =~ ~r/[CQ]/

      for [{x1, y1}, {x2, y2}] <- Enum.chunk_every(shortcut.points, 2, 1, :discard) do
        top = max(min(y1, y2), middle.y)
        bottom = min(max(y1, y2), middle.y + middle.height)

        if top <= bottom do
          xs =
            if y1 == y2 do
              [x1, x2]
            else
              for y <- [top, bottom], do: x1 + (x2 - x1) * (y - y1) / (y2 - y1)
            end

          assert Enum.max(xs) < middle.x or Enum.min(xs) > middle.x + middle.width
        end
      end
    end
  end

  test "expands canvas bounds to enclose stacked self-loops and their labels" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [{"a", width: 64, height: 32}],
        edges: [
          {"a", "a", label: "loop_one"},
          {"a", "a", label: "loop_two"},
          {"a", "a", label: "loop_three"}
        ]
      )

    {:ok, result} = Graph.layout(g, :layered)
    assert length(result.edges) == 3

    for edge <- result.edges do
      for {px, py} <- edge.points do
        assert px >= 0.0 and px <= result.width
        assert py >= 0.0 and py <= result.height
      end

      {lx, ly} = edge.label_pos
      assert lx >= 0.0 and lx <= result.width
      assert ly >= 0.0 and ly <= result.height
    end
  end

  test "orthogonal style emits strictly axis-aligned segments with waypoints and parallel edges" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["a", "b", "c", "d"],
        edges: [
          {"a", "b"},
          {"a", "b", label: "dup"},
          {"b", "c"},
          {"c", "d"},
          {"a", "d"}
        ]
      )

    {:ok, result} = Graph.layout(g, :layered, edge_routing: :orthogonal)

    for edge <- result.edges do
      for [{x1, y1}, {x2, y2}] <- Enum.chunk_every(edge.points, 2, 1, :discard) do
        assert abs(x1 - x2) < 0.05 or abs(y1 - y2) < 0.05,
               "diagonal orthogonal segment on #{edge.id}: {#{x1}, #{y1}} -> {#{x2}, #{y2}}"
      end
    end
  end

  test "handles cycles, self-loops, parallel edges and cluster boxes" do
    {:ok, g} =
      Graph.from_spec(
        nodes: [
          {"a", meta: %{app: "core"}},
          {"b", meta: %{app: "core"}},
          {"c", meta: %{app: "ui"}},
          {"d", meta: %{app: "ui"}}
        ],
        edges: [
          {"a", "b", label: "first"},
          {"a", "b", label: "second"},
          {"b", "c"},
          {"c", "a", label: "back"},
          {"b", "b", label: "loop1"},
          {"b", "b", label: "loop2"},
          {"c", "d"}
        ]
      )

    {:ok, g} = Graph.cluster_by(g, :app)
    {:ok, result} = Graph.layout(g, :layered)
    assert_no_node_overlaps(result.nodes)
    assert length(result.edges) == 7
    assert result.meta.reversed_edges >= 1

    nmap = Result.node_map(result)
    assert nmap["c"].y < nmap["d"].y

    cmap = Result.cluster_map(result)
    core_box = cmap["app:core"]

    for id <- ["a", "b"] do
      node = nmap[id]
      assert core_box.x <= node.x
      assert core_box.y <= node.y
      assert core_box.x + core_box.width >= node.x + node.width
      assert core_box.y + core_box.height >= node.y + node.height
    end
  end

  test "handles empty graphs and enforces option and budget validation" do
    {:ok, empty} = Graph.layout(Graph.new(), :layered)
    assert empty.nodes == []
    assert empty.edges == []
    assert empty.width > 0.0

    {:ok, g} = Graph.from_spec(nodes: ["a"])

    assert {:error, {:invalid_option, :direction, :diagonal}} =
             Graph.layout(g, :layered, direction: :diagonal)

    assert {:error, {:invalid_option, :layer_sep, 0}} =
             Graph.layout(g, :layered, layer_sep: 0)

    assert {:error, {:budget_exceeded, :max_crossing_sweeps, 50, 32}} =
             Graph.layout(g, :layered, crossing_sweeps: 50)
  end
end
