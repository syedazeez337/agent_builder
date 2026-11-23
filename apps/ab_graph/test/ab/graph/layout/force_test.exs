defmodule AB.Graph.Layout.ForceTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Geometry
  alias AB.Graph.Layout.Force
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result

  test "uses exact repulsion on small graphs and produces bounded finite geometry" do
    {:ok, g} =
      Graph.from_spec(
        nodes: ["a", "b", "c", "d", "e"],
        edges: [
          {"a", "b"},
          {"b", "c"},
          {"c", "d"},
          {"d", "a"},
          {"a", "e"}
        ]
      )

    {:ok, result} = Graph.layout(g, :force)
    assert result.layout == :force
    assert result.meta.method == :exact
    assert result.width > 0.0
    assert result.height > 0.0
    assert length(result.nodes) == 5
    assert length(result.edges) == 5

    for node <- result.nodes do
      assert node.x >= 0.0
      assert node.y >= 0.0
      assert node.x + node.width <= result.width + 0.1
      assert node.y + node.height <= result.height + 0.1
    end
  end

  test "separates coincident seeds deterministically in exact and Barnes-Hut paths" do
    {:ok, pair} = Graph.from_spec(nodes: ["a", "b"])
    seeds = %{"a" => {0.0, 0.0}, "b" => {0.0, 0.0}}
    {:ok, res} = Graph.layout(pair, :force, iterations: 10, initial_positions: seeds)
    nmap = Result.node_map(res)
    pa = Geometry.center(PositionedNode.rect(nmap["a"]))
    pb = Geometry.center(PositionedNode.rect(nmap["b"]))
    assert Geometry.distance(pa, pb) > 1.0

    # Adversarial Barnes-Hut fixture: 200 coincident seeds plus one distant outlier.
    ids = for i <- 1..201, do: "n#{i}"
    {:ok, big} = Graph.from_spec(nodes: ids)

    big_seeds =
      Map.new(1..200, fn i -> {"n#{i}", {0.0, 0.0}} end)
      |> Map.put("n201", {50_000.0, 50_000.0})

    {us, {:ok, big_res}} =
      :timer.tc(fn ->
        Graph.layout(big, :force, iterations: 5, initial_positions: big_seeds)
      end)

    assert big_res.meta.method == :barnes_hut
    assert length(big_res.nodes) == 201
    assert div(us, 1_000) < 2_000
  end

  test "Barnes-Hut forces match exact pairwise forces closely on small fixtures" do
    pts =
      for i <- 1..25 do
        angle = i * 2.399963229728653
        r = 40.0 * :math.sqrt(i * 1.0)
        {"p#{i}", r * :math.cos(angle), r * :math.sin(angle)}
      end

    exact = Force.repulsion_forces(pts, 10_000.0, :exact, 0.5)
    bh = Force.repulsion_forces(pts, 10_000.0, :barnes_hut, 0.5)

    for {id, _x, _y} <- pts do
      {ex, ey} = Map.fetch!(exact, id)
      {bx, by} = Map.fetch!(bh, id)
      err = :math.sqrt((ex - bx) * (ex - bx) + (ey - by) * (ey - by))
      mag = max(:math.sqrt(ex * ex + ey * ey), 1.0)
      assert err / mag < 0.15
    end
  end

  test "caps spring weights consistently so parallel edges never weaken attraction" do
    seeds = %{"a" => {0.0, 0.0}, "b" => {300.0, 0.0}}

    {:ok, g_single} = Graph.from_spec(nodes: ["a", "b"], edges: [{"a", "b", weight: 10.0}])

    {:ok, g_parallel} =
      Graph.from_spec(
        nodes: ["a", "b"],
        edges: [{"a", "b", id: "e1", weight: 10.0}, {"a", "b", id: "e2", weight: 1.0}]
      )

    opts = [iterations: 10, ideal_length: 100, gravity: 0, initial_positions: seeds]
    {:ok, r1} = Graph.layout(g_single, :force, opts)
    {:ok, r2} = Graph.layout(g_parallel, :force, opts)

    m1 = Result.node_map(r1)
    m2 = Result.node_map(r2)
    c1a = Geometry.center(PositionedNode.rect(m1["a"]))
    c1b = Geometry.center(PositionedNode.rect(m1["b"]))
    c2a = Geometry.center(PositionedNode.rect(m2["a"]))
    c2b = Geometry.center(PositionedNode.rect(m2["b"]))
    assert_in_delta Geometry.distance(c1a, c1b), Geometry.distance(c2a, c2b), 0.05
  end

  test "switches to Barnes-Hut quadtree above 80 nodes and keeps clusters cohesive" do
    nodes =
      for i <- 1..100 do
        app = if i <= 50, do: "alpha", else: "beta"
        {"n#{String.pad_leading(Integer.to_string(i), 3, "0")}", meta: %{app: app}}
      end

    edges =
      for i <- 1..99, i != 50 do
        u = "n#{String.pad_leading(Integer.to_string(i), 3, "0")}"
        v = "n#{String.pad_leading(Integer.to_string(i + 1), 3, "0")}"
        {u, v}
      end

    {:ok, g} = Graph.from_spec(nodes: nodes, edges: edges)
    {:ok, g} = Graph.cluster_by(g, :app)
    {:ok, result} = Graph.layout(g, :force, iterations: 40)

    assert result.meta.method == :barnes_hut
    assert length(result.nodes) == 100
    assert length(result.clusters) == 2

    nmap = Result.node_map(result)

    alpha_pts =
      for i <- 1..50 do
        id = "n" <> String.pad_leading(Integer.to_string(i), 3, "0")
        Geometry.center(PositionedNode.rect(nmap[id]))
      end

    beta_pts =
      for i <- 51..100 do
        id = "n" <> String.pad_leading(Integer.to_string(i), 3, "0")
        Geometry.center(PositionedNode.rect(nmap[id]))
      end

    assert Geometry.distance(centroid(alpha_pts), centroid(beta_pts)) > 20.0
  end

  test "is deterministic regardless of input insertion order" do
    nodes_a = ["n1", "n2", "n3", "n4", "n5", "n6"]

    edges_a = [
      {"n1", "n2"},
      {"n2", "n3"},
      {"n3", "n4"},
      {"n4", "n5"},
      {"n5", "n6"},
      {"n6", "n1"}
    ]

    {:ok, g1} = Graph.from_spec(nodes: nodes_a, edges: edges_a)
    {:ok, g2} = Graph.from_spec(nodes: Enum.reverse(nodes_a), edges: Enum.reverse(edges_a))

    {:ok, r1} = Graph.layout(g1, :force, iterations: 30)
    {:ok, r2} = Graph.layout(g2, :force, iterations: 30)
    assert r1 == r2
  end

  test "validates warm-start positions, iteration budgets and options" do
    {:ok, empty} = Graph.layout(Graph.new(), :force)
    assert empty.nodes == []

    {:ok, single} = Graph.from_spec(nodes: ["solo"])
    {:ok, res} = Graph.layout(single, :force)
    assert length(res.nodes) == 1

    assert {:error, {:invalid_option, :iterations, 0}} =
             Graph.layout(single, :force, iterations: 0)

    assert {:error, {:budget_exceeded, :max_iterations, 1_000, 500}} =
             Graph.layout(single, :force, iterations: 1_000)

    assert {:error, {:invalid_option, :initial_positions, _}} =
             Graph.layout(single, :force, initial_positions: %{"solo" => {1.0e200, 0.0}})

    huge_seed_opts = [initial_positions: %{"solo" => {Integer.pow(10, 400), 0}}]

    assert {:error, {:invalid_option, :initial_positions, _}} =
             Graph.layout(single, :force, huge_seed_opts)

    assert {:error, {:invalid_option, :theta, -0.5}} = Graph.layout(single, :force, theta: -0.5)
    assert {:error, {:invalid_option, :gravity, -1}} = Graph.layout(single, :force, gravity: -1)
  end

  defp centroid(points) do
    count = length(points)
    {sx, sy} = Enum.reduce(points, {0.0, 0.0}, fn {x, y}, {ax, ay} -> {ax + x, ay + y} end)
    {sx / count, sy / count}
  end
end
