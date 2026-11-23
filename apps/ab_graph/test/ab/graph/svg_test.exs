defmodule AB.Graph.SVGTest do
  use ExUnit.Case, async: true

  alias AB.Graph
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Layout.RoutedEdge
  alias AB.Graph.SVG

  @snapshots_dir Path.expand("../../fixtures/snapshots", __DIR__)

  defp assert_valid_xml_svg(svg) do
    assert String.starts_with?(svg, "<svg ")
    assert String.ends_with?(svg, "</svg>\n")
    refute String.contains?(svg, "\r")
    refute Regex.match?(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, svg)
    assert {doc, []} = :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)
    doc
  end

  defp read_snapshot(name) do
    @snapshots_dir
    |> Path.join(name)
    |> File.read!()
    |> String.replace("\r\n", "\n")
  end

  defp fixture_spec(reverse?) do
    clusters = [
      {"app:core", label: "core", kind: :app},
      {"app:web", label: "web", kind: :app}
    ]

    nodes = [
      %{
        id: "AB.Core",
        label: "AB.Core",
        cluster: "app:core",
        weight: 50,
        churn: 12,
        href: "/components/AB.Core"
      },
      %{
        id: "AB.Core.Worker",
        label: "AB.Core.Worker",
        cluster: "app:core",
        weight: 30,
        churn: 6
      },
      %{
        id: "AB.Web",
        label: "AB.Web",
        cluster: "app:web",
        weight: 20,
        churn: 2,
        href: "/components/AB.Web"
      },
      %{
        id: "AB.Web.View",
        label: "AB.Web.View",
        cluster: "app:web",
        weight: 10,
        churn: 0
      }
    ]

    edges = [
      {"AB.Core", "AB.Core.Worker", label: "starts"},
      {"AB.Core", "AB.Web", label: "serves"},
      {"AB.Web", "AB.Web.View", label: "renders"}
    ]

    if reverse? do
      [
        clusters: Enum.reverse(clusters),
        nodes: Enum.reverse(nodes),
        edges: Enum.reverse(edges)
      ]
    else
      [clusters: clusters, nodes: nodes, edges: edges]
    end
  end

  describe "golden SVG snapshots for all four layouts" do
    test "layered matches golden snapshot byte-for-byte" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"a", label: "Alpha", width: 80, height: 40},
            {"b", label: "Beta", width: 80, height: 40}
          ],
          edges: [{"a", "b"}]
        )

      opts = [
        direction: :top_to_bottom,
        layer_sep: 40,
        padding: 20,
        edge_routing: :straight,
        id_prefix: "snap"
      ]

      {:ok, svg} = Graph.render_svg(g, :layered, opts)
      assert_valid_xml_svg(svg)
      assert svg == read_snapshot("layered.svg")
    end

    test "tidy_tree matches golden snapshot byte-for-byte" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"root", label: "Root", width: 80, height: 40},
            {"l", label: "Left", width: 80, height: 40},
            {"r", label: "Right", width: 80, height: 40}
          ],
          edges: [{"root", "l"}, {"root", "r"}]
        )

      opts = [
        level_sep: 40,
        sibling_sep: 20,
        padding: 20,
        edge_routing: :orthogonal,
        id_prefix: "snap"
      ]

      {:ok, svg} = Graph.render_svg(g, :tidy_tree, opts)
      assert_valid_xml_svg(svg)
      assert svg == read_snapshot("tidy_tree.svg")
    end

    test "force matches golden snapshot byte-for-byte" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"a", label: "Alpha", width: 80, height: 40},
            {"b", label: "Beta", width: 80, height: 40}
          ],
          edges: [{"a", "b"}]
        )

      opts = [
        padding: 20,
        iterations: 1,
        ideal_length: 100,
        gravity: 0,
        initial_positions: %{"a" => {0.0, 0.0}, "b" => {100.0, 0.0}},
        id_prefix: "snap"
      ]

      {:ok, svg} = Graph.render_svg(g, :force, opts)
      assert_valid_xml_svg(svg)
      assert svg == read_snapshot("force.svg")
    end

    test "treemap matches golden snapshot byte-for-byte" do
      {:ok, g} =
        Graph.from_spec(
          nodes: [
            {"a", label: "Core", weight: 60, churn: 10},
            {"b", label: "Web", weight: 40, churn: 0}
          ]
        )

      opts = [
        width: 200,
        height: 100,
        padding: 0,
        id_prefix: "snap"
      ]

      {:ok, svg} = Graph.render_svg(g, :treemap, opts)

      assert_valid_xml_svg(svg)
      assert svg == read_snapshot("treemap.svg")
    end
  end

  describe "permutation determinism, scoping and treemap cascade" do
    for engine <- [:layered, :tidy_tree, :force, :treemap] do
      test "#{engine} produces identical valid XML SVG regardless of insertion order" do
        engine = unquote(engine)
        {:ok, g1} = Graph.from_spec(fixture_spec(false))
        {:ok, g2} = Graph.from_spec(fixture_spec(true))

        {:ok, svg1} = Graph.render_svg(g1, engine, title: "Perm #{engine}")
        {:ok, svg2} = Graph.render_svg(g2, engine, title: "Perm #{engine}")

        assert_valid_xml_svg(svg1)
        assert svg1 == svg2
      end
    end

    test "reordering unlabeled parallel edges in from_spec produces identical SVG" do
      {:ok, g1} =
        Graph.from_spec(
          nodes: ["a", "b"],
          edges: [{"a", "b", label: "z"}, {"a", "b", label: "a"}]
        )

      {:ok, g2} =
        Graph.from_spec(
          nodes: ["b", "a"],
          edges: [{"a", "b", label: "a"}, {"a", "b", label: "z"}]
        )

      {:ok, svg1} = Graph.render_svg(g1, :layered)
      {:ok, svg2} = Graph.render_svg(g2, :layered)
      assert svg1 == svg2
    end

    test "scopes CSS rules and marker IDs so light and dark inline SVGs coexist safely" do
      {:ok, g} = Graph.from_spec(fixture_spec(false))
      {:ok, light_svg} = Graph.render_svg(g, :layered, theme: :light, id_prefix: "view-light")
      {:ok, dark_svg} = Graph.render_svg(g, :layered, theme: :dark, id_prefix: "view-dark")

      assert_valid_xml_svg(light_svg)
      assert_valid_xml_svg(dark_svg)
      assert light_svg =~ ~s(<svg id="view-light")
      assert light_svg =~ "#view-light .ab-graph-node-rect"
      assert light_svg =~ ~s{marker-end="url(#view-light-arrow)"}
      assert dark_svg =~ ~s(<svg id="view-dark")
      assert dark_svg =~ "#view-dark .ab-graph-node-rect"
      assert dark_svg =~ ~s{marker-end="url(#view-dark-arrow)"}
    end

    test "treemap heat fills override base node-rect stylesheet at distinct heat levels" do
      {:ok, g} = Graph.from_spec(fixture_spec(false))
      {:ok, light_svg} = Graph.render_svg(g, :treemap, theme: :light, id_prefix: "tm-l")
      {:ok, dark_svg} = Graph.render_svg(g, :treemap, theme: :dark, id_prefix: "tm-d")

      assert_valid_xml_svg(light_svg)
      assert_valid_xml_svg(dark_svg)

      # Scoped heat CSS rules outrank base .ab-graph-node-rect and inline style matches palette.
      assert light_svg =~ "#tm-l .ab-graph-node-rect.ab-graph-heat-4 { fill: #fca5a5; }"
      assert light_svg =~ "#tm-l .ab-graph-node-rect.ab-graph-heat-0 { fill: #dbeafe; }"
      assert light_svg =~ ~s(class="ab-graph-node-rect ab-graph-heat-4")
      assert light_svg =~ ~s(style="fill: #fca5a5")
      assert light_svg =~ ~s(class="ab-graph-node-rect ab-graph-heat-0")
      assert light_svg =~ ~s(style="fill: #dbeafe")

      assert dark_svg =~ "#tm-d .ab-graph-node-rect.ab-graph-heat-4 { fill: #991b1b; }"
      assert dark_svg =~ ~s(style="fill: #991b1b")
      assert dark_svg =~ ~s(style="fill: #1e3a5f")
    end
  end

  describe "escaping, context-specific validation and budgets" do
    test "escapes XML special characters, Unicode, CRLF and controls and parses via xmerl" do
      forbidden = "\x00\x08\x0B\x0C" <> <<0x85::utf8, 0xFFFE::utf8, 0x1FFFE::utf8>>

      {:ok, g} =
        Graph.from_spec(
          clusters: [{"c<1>", label: "Dir & <Core>"}],
          nodes: [
            {"a&b", label: "Line 1\r\n<script>\"'&'" <> forbidden, cluster: "c<1>"},
            {"c", label: "café 日本語 " <> <<0x10400::utf8>>, cluster: "c<1>"}
          ],
          edges: [{"a&b", "c", label: "x < y & z"}]
        )

      {:ok, svg} = Graph.render_svg(g, :layered, title: "A & <B>")
      assert_valid_xml_svg(svg)
      assert svg =~ "<title>A &amp; &lt;B&gt;</title>"
      assert svg =~ "Dir &amp; &lt;Core&gt;"
      assert svg =~ "&lt;script&gt;&quot;&#39;&amp;&#39;"
      assert svg =~ "café 日本語 " <> <<0x10400::utf8>>
      assert svg =~ "x &lt; y &amp; z"
      refute svg =~ "<script>"
    end

    test "rejects unsafe hrefs, malformed Result fields, CSS injection and SVG byte budgets" do
      for bad_href <- ["javascript:alert(1)", "/\\evil.example", "/" <> <<0xFFFE::utf8>> <> "/e"] do
        bad_result = %Result{
          layout: :layered,
          width: 100.0,
          height: 100.0,
          nodes: [
            %PositionedNode{
              id: "x",
              label: "X",
              x: 10.0,
              y: 10.0,
              width: 50.0,
              height: 30.0,
              href: bad_href
            }
          ]
        }

        assert {:error, {:unsafe_href, "x", ^bad_href}} = SVG.render(bad_result)
      end

      bad_layout = %Result{layout: :"bad\"layout", width: 10.0, height: 10.0}
      assert {:error, {:invalid_result, :layout, _}} = SVG.render(bad_layout)

      bad_depth = %Result{
        layout: :layered,
        width: 100.0,
        height: 100.0,
        clusters: [
          %PositionedCluster{
            id: "c1",
            label: "C1",
            x: 0.0,
            y: 0.0,
            width: 50.0,
            height: 50.0,
            depth: -1
          }
        ]
      }

      assert {:error, {:invalid_result, :depth, -1}} = SVG.render(bad_depth)

      bad_path = %Result{
        layout: :layered,
        width: 100.0,
        height: 100.0,
        edges: [
          %RoutedEdge{
            id: "e1",
            source: "a",
            target: "b",
            points: [],
            path_d: "M 0 0\" onload=\"alert(1)"
          }
        ]
      }

      assert {:error, {:invalid_result, :path_d, _}} = SVG.render(bad_path)

      {:ok, g} = Graph.from_spec(nodes: ["a"])
      {:ok, res} = Graph.layout(g, :layered)

      assert {:error, {:invalid_option, :font_family, _}} =
               SVG.render(res, font_family: "monospace; } body { display: none")

      assert {:error, {:budget_exceeded, :max_svg_bytes, _, 100}} =
               SVG.render(res, max_svg_bytes: 100)

      assert {:error, {:invalid_option, :theme, :neon}} = SVG.render(res, theme: :neon)

      assert {:error, {:invalid_option, :id_prefix, "123 bad"}} =
               SVG.render(res, id_prefix: "123 bad")

      assert {:error, {:invalid_option, :font_size, 0}} = SVG.render(res, font_size: 0)
    end
  end
end
