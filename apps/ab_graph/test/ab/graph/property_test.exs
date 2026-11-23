defmodule AB.Graph.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Graph
  alias AB.Graph.Clustering
  alias AB.Graph.Geometry
  alias AB.Graph.Label
  alias AB.Graph.Node
  alias AB.Graph.SVG

  defp finite_float(min_val, max_val) do
    StreamData.float(min: min_val, max: max_val)
  end

  defp xml_text_gen do
    StreamData.one_of([
      StreamData.string(:printable, max_length: 60),
      StreamData.binary(max_length: 60)
    ])
  end

  defp valid_id_gen do
    StreamData.string(:alphanumeric, min_length: 1, max_length: 12)
  end

  defp path_segment_gen do
    StreamData.string(:alphanumeric, min_length: 1, max_length: 10)
  end

  defp rect_and_point_gen do
    StreamData.tuple({
      finite_float(-500.0, 500.0),
      finite_float(-500.0, 500.0),
      StreamData.float(min: 1.0, max: 300.0),
      StreamData.float(min: 1.0, max: 300.0),
      finite_float(-1_000.0, 1_000.0),
      finite_float(-1_000.0, 1_000.0)
    })
  end

  defp path_parts_gen do
    StreamData.tuple({
      StreamData.list_of(path_segment_gen(), min_length: 1, max_length: 5),
      path_segment_gen()
    })
  end

  defp bad_dimension_pair_gen do
    bad_num =
      StreamData.one_of([
        StreamData.integer(-100..0),
        StreamData.constant(Integer.pow(10, 400)),
        StreamData.constant(1.0e250),
        StreamData.constant("not_a_number")
      ])

    StreamData.tuple({valid_id_gen(), bad_num})
  end

  defp dag_spec_gen do
    StreamData.bind(StreamData.integer(1..10), fn n ->
      pair_count = div(n * (n - 1), 2)

      StreamData.bind(
        StreamData.tuple({
          StreamData.list_of(StreamData.integer(1..100), length: n),
          StreamData.list_of(StreamData.boolean(), length: pair_count)
        }),
        fn {weights, flags} ->
          nodes =
            for {w, i} <- Enum.with_index(weights, 1) do
              {"n#{i}", label: "Node #{i}", weight: w, churn: rem(w, 10)}
            end

          pairs =
            for i <- 1..n//1, j <- (i + 1)..n//1 do
              {"n#{i}", "n#{j}"}
            end

          edges =
            pairs
            |> Enum.zip(flags)
            |> Enum.filter(fn {_pair, keep?} -> keep? end)
            |> Enum.map(fn {pair, _} -> pair end)

          StreamData.constant({nodes, edges})
        end
      )
    end)
  end

  defp tree_spec_gen do
    StreamData.map(StreamData.integer(1..15), fn n ->
      nodes =
        for i <- 1..n//1 do
          {"t#{i}", width: 40 + rem(i * 13, 60), height: 24 + rem(i * 7, 20)}
        end

      edges =
        for i <- 2..n//1 do
          parent = rem(i * 7, i - 1) + 1
          {"t#{parent}", "t#{i}"}
        end

      {nodes, edges}
    end)
  end

  describe "geometry and label properties" do
    property "format_number never emits -0 or trailing decimal zeros" do
      check all(x <- finite_float(-10_000.0, 10_000.0)) do
        str = Geometry.format_number(x)
        refute str == "-0"
        refute String.ends_with?(str, ".")

        if String.contains?(str, ".") do
          refute String.ends_with?(str, "0")
        end

        assert {_, ""} = Float.parse(str)
      end
    end

    property "clip_to_rect always lands within the rectangle bounds" do
      check all({rx, ry, rw, rh, tx, ty} <- rect_and_point_gen()) do
        rect = %{x: rx, y: ry, width: rw, height: rh}
        {cx, cy} = Geometry.clip_to_rect(rect, {tx, ty})
        assert cx >= rx - 1.0e-5 and cx <= rx + rw + 1.0e-5
        assert cy >= ry - 1.0e-5 and cy <= ry + rh + 1.0e-5
      end
    end

    property "escape_xml always produces valid XML text parsed by xmerl" do
      check all(text <- xml_text_gen()) do
        xml = "<t>" <> Label.escape_xml(text) <> "</t>"
        assert {_doc, []} = :xmerl_scan.string(:binary.bin_to_list(xml), quiet: true)
      end
    end
  end

  describe "cross-platform path and href validation properties" do
    property "directory_segments matches identically for Windows and POSIX separators" do
      check all({dirs, file} <- path_parts_gen()) do
        posix = Enum.join(dirs ++ [file <> ".ex"], "/")
        windows = Enum.join(dirs ++ [file <> ".ex"], "\\")
        assert Clustering.directory_segments(posix) == dirs
        assert Clustering.directory_segments(windows) == dirs
      end
    end

    property "component_href always produces a validated href containing no backslashes" do
      check all(id <- StreamData.string(:printable, min_length: 1, max_length: 40)) do
        {:ok, href} = Node.component_href(id)
        assert {:ok, ^href} = Node.validate_href(href)
        refute String.contains?(href, "\\")
        assert String.starts_with?(href, "/components/")
      end
    end

    property "Node.new never raises on arbitrary invalid dimensions" do
      check all({id, bad_num} <- bad_dimension_pair_gen()) do
        assert {:error, {:invalid_dimension, :width, ^bad_num}} = Node.new(id, width: bad_num)
      end
    end
  end

  describe "layout engine invariants" do
    property "layered, force and treemap are order-independent and produce valid SVG" do
      check all({nodes, edges} <- dag_spec_gen(), max_runs: 20) do
        {:ok, g1} = Graph.from_spec(nodes: nodes, edges: edges)
        {:ok, g2} = Graph.from_spec(nodes: Enum.reverse(nodes), edges: Enum.reverse(edges))

        for engine <- [:layered, :force, :treemap] do
          {:ok, r1} = Graph.layout(g1, engine, iterations: 10)
          {:ok, r2} = Graph.layout(g2, engine, iterations: 10)
          assert r1 == r2
          assert length(r1.nodes) == length(nodes)
          assert r1.width >= 0.0
          assert r1.height >= 0.0
          assert {:ok, svg} = SVG.render(r1)
          assert {_doc, []} = :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)
        end
      end
    end

    property "tidy_tree lays out arbitrary variable-width trees without node overlaps" do
      check all({nodes, edges} <- tree_spec_gen(), max_runs: 25) do
        {:ok, g} = Graph.from_spec(nodes: nodes, edges: edges)
        {:ok, res} = Graph.layout(g, :tidy_tree)
        assert length(res.nodes) == length(nodes)

        for a <- res.nodes, b <- res.nodes, a.id < b.id do
          separated? =
            a.x + a.width <= b.x + 0.01 or
              b.x + b.width <= a.x + 0.01 or
              a.y + a.height <= b.y + 0.01 or
              b.y + b.height <= a.y + 0.01

          assert separated?
        end
      end
    end
  end
end
