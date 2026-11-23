defmodule AB.GraphTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Cluster
  alias AB.Graph.Clustering
  alias AB.Graph.Edge
  alias AB.Graph.Label
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Node

  defmodule CustomLayout do
    @behaviour AB.Graph.Layout

    @impl AB.Graph.Layout
    def layout(graph, _opts) do
      nodes =
        graph
        |> Graph.nodes()
        |> Enum.with_index()
        |> Enum.map(fn {node, idx} ->
          %PositionedNode{
            id: node.id,
            label: node.label,
            x: idx * 100.0,
            y: 0.0,
            width: 80.0,
            height: 32.0
          }
        end)

      {:ok, %Result{layout: :custom, width: 200.0, height: 64.0, nodes: nodes}}
    end
  end

  describe "graph construction and queries" do
    test "builds a validated graph via builder functions and queries deterministically" do
      {:ok, g} = Graph.new(%{name: "sample"}) |> Graph.add_cluster("c1", label: "Core")
      {:ok, g} = Graph.add_node(g, "b", label: "Beta", cluster: "c1")
      {:ok, g} = Graph.add_node(g, "a", label: "Alpha", cluster: "c1")
      {:ok, g} = Graph.add_edge(g, "a", "b", label: "calls")
      {:ok, g} = Graph.add_edge(g, "a", "b", label: "again")

      assert :ok == Graph.validate(g)
      assert Enum.map(Graph.nodes(g), & &1.id) == ["a", "b"]
      assert Enum.map(Graph.edges(g), & &1.id) == ["a->b", "a->b#2"]
      assert Enum.map(Graph.clusters(g), & &1.id) == ["c1"]
      assert Graph.neighbors(g, "a", :out) == ["b"]
      assert Graph.neighbors(g, "b", :in) == ["a"]
      assert Graph.neighbors(g, "a", :in) == []
      assert length(Graph.out_edges(g, "a")) == 2
      assert length(Graph.in_edges(g, "b")) == 2
      assert {:ok, %Node{id: "a"}} = Graph.get_node(g, "a")
      assert {:ok, %Edge{id: "a->b"}} = Graph.get_edge(g, "a->b")
      assert {:ok, %Cluster{id: "c1"}} = Graph.get_cluster(g, "c1")

      g2 = Graph.remove_node(g, "a")
      assert Enum.map(Graph.nodes(g2), & &1.id) == ["b"]
      assert Graph.edges(g2) == []

      g3 = Graph.remove_cluster(g2, "c1")
      assert Graph.clusters(g3) == []
      {:ok, b} = Graph.get_node(g3, "b")
      assert b.cluster == nil
    end

    test "canonicalizes unlabeled parallel edges in from_spec regardless of input order" do
      {:ok, g1} =
        Graph.from_spec(
          nodes: ["a", "b"],
          edges: [
            {"a", "b", label: "second"},
            {"a", "b", label: "first"}
          ]
        )

      {:ok, g2} =
        Graph.from_spec(
          nodes: ["b", "a"],
          edges: [
            {"a", "b", label: "first"},
            {"a", "b", label: "second"}
          ]
        )

      assert g1 == g2
    end

    test "supports custom layout behaviour modules" do
      {:ok, g} = Graph.from_spec(nodes: ["a", "b"])
      assert {:ok, %Result{layout: :custom, nodes: nodes}} = Graph.layout(g, CustomLayout)
      assert Enum.map(nodes, & &1.id) == ["a", "b"]
    end
  end

  describe "validation, numeric bounds and failure cases" do
    test "rejects duplicate node, edge and cluster ids" do
      {:ok, g} = Graph.new() |> Graph.add_node("a")
      assert {:error, {:duplicate_node, "a"}} = Graph.add_node(g, "a")

      {:ok, g} = Graph.add_cluster(g, "c1")
      assert {:error, {:duplicate_cluster, "c1"}} = Graph.add_cluster(g, "c1")

      {:ok, g} = Graph.add_edge(g, "a", "a", id: "e1")
      assert {:error, {:duplicate_edge, "e1"}} = Graph.add_edge(g, "a", "a", id: "e1")
    end

    test "preserves caller inputs in errors and bounds oversized numbers without raising" do
      huge_int = Integer.pow(10, 400)

      assert {:error, {:invalid_node_id, ""}} = Node.new("")
      assert {:error, {:invalid_node_id, 42}} = Node.new(42)
      assert {:error, {:invalid_node_id, <<0xFF, 0xFE>>}} = Node.new(<<0xFF, 0xFE>>)
      assert {:error, {:invalid_node_id, "bad\nid"}} = Node.new("bad\nid")
      assert {:error, {:invalid_node_id, "bad\x00id"}} = Node.new("bad\x00id")
      assert {:error, {:invalid_label, <<0xFF>>}} = Node.new("a", label: <<0xFF>>)
      assert {:error, {:invalid_dimension, :width, 0}} = Node.new("a", width: 0)
      assert {:error, {:invalid_dimension, :height, -5}} = Node.new("a", height: -5)
      assert {:error, {:invalid_dimension, :width, ^huge_int}} = Node.new("a", width: huge_int)
      assert {:error, {:invalid_weight, -1}} = Node.new("a", weight: -1)
      assert {:error, {:invalid_weight, ^huge_int}} = Node.new("a", weight: huge_int)
      assert {:error, {:invalid_weight, 1.0e200}} = Node.new("a", weight: 1.0e200)
      assert {:error, {:invalid_churn, -0.5}} = Node.new("a", churn: -0.5)
      assert {:error, {:invalid_churn, ^huge_int}} = Node.new("a", churn: huge_int)
      assert {:error, {:invalid_weight, ^huge_int}} = Edge.new("a", "b", weight: huge_int)
      assert {:error, {:invalid_attrs, [:not_kw]}} = Node.new("a", [:not_kw])
    end

    test "validates safe href links, rejects backslash and stripped-char bypasses" do
      assert {:ok, _} = Node.new("a", href: "/components/AB.Graph")
      assert {:ok, _} = Node.new("a", href: "#node-a")
      assert {:ok, _} = Node.new("a", href: "https://example.com/docs")
      assert {:ok, _} = Node.new("a", href: "docs/guide.html")
      assert {:ok, "/components/AB.Foo%2Fbar%3Fx%3D1"} = Node.component_href("AB.Foo/bar?x=1")

      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "/\\evil.example")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "/" <> <<0xFFFE::utf8>> <> "/evil")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "/" <> <<0xFFFF::utf8>> <> "/evil")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "http://evil\\host")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "javascript:alert(1)")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "JAVASCRIPT:void(0)")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "data:text/html,<svg/>")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "//evil.example/x")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: " /leading")
      assert {:error, {:unsafe_href, _}} = Node.new("a", href: "/bad\npath")
    end

    test "validates malformed graph structs and key mismatches without raising" do
      {:ok, node_a} = Node.new("a")

      mismatched = %Graph{nodes: %{"k1" => node_a, "k2" => node_a}}
      assert {:error, {:mismatched_node_key, _, "a"}} = Graph.validate(mismatched)
      assert {:error, {:mismatched_node_key, _, "a"}} = Graph.layout(mismatched, :layered)

      bad_entry = %Graph{nodes: %{"a" => :not_a_node}}
      assert {:error, {:invalid_node_entry, "a", :not_a_node}} = Graph.validate(bad_entry)

      bad_field = %Graph{nodes: :not_a_map}
      assert {:error, {:invalid_graph_field, :nodes, :not_a_map}} = Graph.validate(bad_field)
    end

    test "rejects missing endpoints, unknown clusters, cluster cycles and budget violations" do
      {:ok, g} = Graph.new() |> Graph.add_node("a")
      {:ok, g} = Graph.add_edge(g, "a", "missing")
      assert {:error, {:unknown_edge_endpoint, "a->missing", "missing"}} = Graph.validate(g)

      {:ok, g2} = Graph.new() |> Graph.add_node("a", cluster: "ghost")
      assert {:error, {:unknown_cluster, "a", "ghost"}} = Graph.validate(g2)

      assert {:error, {:self_parent_cluster, "c1"}} = Cluster.new("c1", parent: "c1")

      {:ok, g3} = Graph.new() |> Graph.add_cluster("c1", parent: "c2")
      {:ok, g3} = Graph.add_cluster(g3, "c2", parent: "c1")
      assert {:error, {:cluster_cycle, ["c1", "c2", "c1"]}} = Graph.validate(g3)

      # A 3-cluster cycle entered from a non-cycle child still reports the canonical rotated cycle.
      {:ok, g3b} =
        Graph.new()
        |> Graph.add_cluster("a", parent: "c3")
        |> then(fn {:ok, g} -> Graph.add_cluster(g, "c3", parent: "c1") end)
        |> then(fn {:ok, g} -> Graph.add_cluster(g, "c1", parent: "c2") end)
        |> then(fn {:ok, g} -> Graph.add_cluster(g, "c2", parent: "c3") end)

      assert {:error, {:cluster_cycle, ["c1", "c2", "c3", "c1"]}} = Graph.validate(g3b)

      {:ok, g4} = Graph.new() |> Graph.add_cluster("c1", parent: "missing_parent")
      assert {:error, {:unknown_parent_cluster, "c1", "missing_parent"}} = Graph.validate(g4)

      # Budget checks: max_nodes, max_label_bytes and cluster max_depth.
      assert {:error, {:budget_exceeded, :max_nodes, 3, 2}} =
               Graph.from_spec([nodes: ["a", "b", "c"]], max_nodes: 2)

      long_label = String.duplicate("x", 5_000)

      assert {:error, {:budget_exceeded, :max_label_bytes, 5_000, 4_096}} =
               Node.new("a", label: long_label)

      # Deep cluster chain validates in O(C) and enforces max_depth.
      deep_clusters =
        for i <- 1..200 do
          if i == 1, do: {"c1", []}, else: {"c#{i}", parent: "c#{i - 1}"}
        end

      {:ok, deep_g} = Graph.from_spec(clusters: deep_clusters)
      assert :ok == Graph.validate(deep_g)

      assert {:error, {:budget_exceeded, :max_depth, _, 50}} =
               Graph.validate(deep_g, max_depth: 50)
    end

    test "rejects unknown layout engines and invalid specs" do
      {:ok, g} = Graph.from_spec(nodes: ["a"])
      assert {:error, {:unknown_layout, :radial}} = Graph.layout(g, :radial)
      assert {:error, {:invalid_options, :bad}} = Graph.layout(g, :layered, :bad)
      assert {:error, {:invalid_spec, 123}} = Graph.from_spec(123)
      assert {:error, {:invalid_edge_spec, :oops}} = Graph.from_spec(edges: [:oops])
    end
  end

  describe "cross-platform clustering and labels" do
    test "clusters by app from atom or string metadata" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"n1", meta: %{app: :ab_graph}},
            {"n2", meta: %{app: "ab_graph"}},
            {"n3", meta: %{app: :ab_policy}},
            {"n4", meta: %{}}
          ]
        )

      {:ok, clustered} = Graph.cluster_by(g, :app)
      assert :ok == Graph.validate(clustered)
      assert Enum.map(Graph.clusters(clustered), & &1.id) == ["app:ab_graph", "app:ab_policy"]

      {:ok, n1} = Graph.get_node(clustered, "n1")
      {:ok, n2} = Graph.get_node(clustered, "n2")
      {:ok, n4} = Graph.get_node(clustered, "n4")
      assert n1.cluster == "app:ab_graph"
      assert n2.cluster == "app:ab_graph"
      assert n4.cluster == nil
    end

    test "normalizes Windows, UNC and POSIX directory paths consistently" do
      assert Clustering.directory_segments("apps\\ab_graph\\lib\\graph.ex") == [
               "apps",
               "ab_graph",
               "lib"
             ]

      assert Clustering.directory_segments("apps/ab_graph//lib/./graph.ex") == [
               "apps",
               "ab_graph",
               "lib"
             ]

      assert Clustering.directory_segments("C:\\repo\\apps\\ab_graph\\mix.exs") == [
               "C:",
               "repo",
               "apps",
               "ab_graph"
             ]

      assert Clustering.directory_segments("\\\\server\\share\\src\\mod.ex") == [
               "//server/share",
               "src"
             ]

      assert Clustering.directory_segments("mix.exs") == ["."]
      assert Clustering.directory_segments("a/b/../c/file.ex") == ["a", "c"]

      assert Clustering.directory_segments("apps/ab_graph/lib/x.ex", depth: 2) == [
               "apps",
               "ab_graph"
             ]
    end

    test "supports case-insensitive directory clustering for Windows and macOS" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"a", meta: %{path: "Apps\\AB_Graph\\Lib\\a.ex"}},
            {"b", meta: %{path: "apps/ab_graph/lib/b.ex"}}
          ]
        )

      {:ok, sensitive} = Graph.cluster_by(g, :directory, nested: false, case_sensitive: true)
      assert length(Graph.clusters(sensitive)) == 2

      {:ok, insensitive} = Graph.cluster_by(g, :directory, nested: false, case_sensitive: false)
      assert length(Graph.clusters(insensitive)) == 1
      {:ok, na} = Graph.get_node(insensitive, "a")
      {:ok, nb} = Graph.get_node(insensitive, "b")
      assert na.cluster == nb.cluster
    end

    test "builds nested directory cluster hierarchies and validates clustering options" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"a", meta: %{path: "apps/ab_graph/lib/a.ex"}},
            {"b", meta: %{path: "apps/ab_graph/test/b.exs"}}
          ]
        )

      {:ok, nested} = Graph.cluster_by(g, :directory, nested: true)
      assert :ok == Graph.validate(nested)
      {:ok, lib_c} = Graph.get_cluster(nested, "dir:apps/ab_graph/lib")
      assert lib_c.parent == "dir:apps/ab_graph"
      {:ok, app_c} = Graph.get_cluster(nested, "dir:apps/ab_graph")
      assert app_c.parent == "dir:apps"

      assert {:error, {:invalid_option, :depth, 0}} = Graph.cluster_by(g, :directory, depth: 0)
      assert {:error, {:invalid_cluster_strategy, :bad}} = Graph.cluster_by(g, :bad)
    end

    test "bounds path length, depth, cluster count and ID size before allocating prefixes" do
      too_long_path = String.duplicate("a/", 2_500) <> "file.ex"

      assert {:error, {:budget_exceeded, :max_path_bytes, _, 4_096}} =
               Clustering.directory_segments(too_long_path)

      deep_path = String.duplicate("d/", 600) <> "file.ex"

      assert {:error, {:budget_exceeded, :max_depth, 599, 512}} =
               Clustering.directory_segments(deep_path)

      assert {:error, {:budget_exceeded, :max_depth, 9, 5}} =
               Clustering.directory_segments("a/b/c/d/e/f/g/h/i/j/file.ex", max_depth: 5)

      assert {:error, {:invalid_option, :is_directory, :yes}} =
               Clustering.directory_segments("a/b", is_directory: :yes)

      assert {:error, {:invalid_path, <<0xFF, 0xFE>>}} =
               Clustering.directory_segments(<<0xFF, 0xFE>>)

      {:ok, g_long} = Graph.from_spec(nodes: [{"n1", meta: %{path: too_long_path}}])

      assert {:error, {:budget_exceeded, :max_path_bytes, _, 4_096}} =
               Graph.cluster_by(g_long, :directory)

      {:ok, g_deep} = Graph.from_spec(nodes: [{"n1", meta: %{path: deep_path}}])

      assert {:error, {:budget_exceeded, :max_depth, 599, 512}} =
               Graph.cluster_by(g_deep, :directory)

      many_nodes =
        for i <- 1..10 do
          {"n#{i}", meta: %{path: "top#{i}/mid/leaf/mod.ex"}}
        end

      {:ok, g_many} = Graph.from_spec(nodes: many_nodes)

      assert {:error, {:budget_exceeded, :max_clusters, 6, 5}} =
               Graph.cluster_by(g_many, :directory, max_clusters: 5)

      {:ok, g_long_id} =
        Graph.from_spec(nodes: [{"n1", meta: %{path: "very_long_directory_name/sub/mod.ex"}}])

      assert {:error, {:budget_exceeded, :max_id_bytes, _, 16}} =
               Graph.cluster_by(g_long_id, :directory, max_id_bytes: 16)

      app_nodes = for i <- 1..5, do: {"n#{i}", meta: %{app: "app#{i}"}}
      {:ok, g_apps} = Graph.from_spec(nodes: app_nodes)

      assert {:error, {:budget_exceeded, :max_clusters, 3, 2}} =
               Graph.cluster_by(g_apps, :app, max_clusters: 2)

      huge = Integer.pow(10, 400)
      {:ok, c1} = Cluster.new("c1")
      pn = %PositionedNode{id: "n1", label: "n1", x: 0.0, y: 0.0, width: 40.0, height: 20.0}

      assert {:error, {:invalid_option, :cluster_padding, ^huge}} =
               Clustering.compute_boxes(%{"c1" => c1}, [pn], cluster_padding: huge)

      limit = AB.Graph.Budget.max_canvas()

      assert {:error, {:budget_exceeded, :max_canvas, ^huge, ^limit}} =
               Clustering.compute_boxes(%{"c1" => c1}, [%{pn | x: huge}])
    end

    test "rejects invalid specs, validate opts, atom kinds and title budgets" do
      {:ok, node} = Node.new("a")
      assert {:error, {:invalid_spec, ^node}} = Graph.from_spec(node)
      assert {:error, {:invalid_kind, :"bad\nkind"}} = Node.new("a", kind: :"bad\nkind")

      {:ok, g} = Graph.from_spec(nodes: ["a"])
      assert {:error, {:invalid_options, :bad}} = Graph.validate(g, :bad)

      assert {:error, {:budget_exceeded, :max_label_bytes, 16, 4}} =
               Graph.render_svg(g, :layered, max_label_bytes: 4, title: "0123456789abcdef")

      empty_res = %Result{layout: :layered, width: 10.0, height: 10.0}

      assert {:error, {:invalid_argument, :translate, _}} =
               Result.translate(empty_res, Integer.pow(10, 400), 0)
    end

    test "normalizes CRLF, CR, Unicode and invalid XML control characters in labels" do
      assert Label.normalize("line1\r\nline2\rline3") == "line1\nline2\nline3"
      assert Label.normalize("ok\x00\x07\x1Ftext") == "oktext"

      assert Label.escape_xml("<tag attr=\"a&b\">'c'</tag>") ==
               "&lt;tag attr=&quot;a&amp;b&quot;&gt;&#39;c&#39;&lt;/tag&gt;"

      {w_ascii, _} = Label.measure("hello")
      {w_cjk, _} = Label.measure("日本語文字")
      assert w_cjk >= w_ascii
      assert Label.truncate("abcdef", 5) == "ab..."
      assert Label.truncate("abcdef", 2) == "ab"
    end
  end
end
