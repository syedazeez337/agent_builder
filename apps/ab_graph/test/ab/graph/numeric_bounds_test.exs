defmodule AB.Graph.NumericBoundsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.SVG

  @engines [:layered, :tidy_tree, :force, :treemap]

  # Finite values at and around every accepted boundary, including subnormals.
  @extremes [
    0,
    0.0,
    5.0e-324,
    1.0e-320,
    2.225e-308,
    1.0e-300,
    1.0e-13,
    1.0e-12,
    1.0e-10,
    1.0e-7,
    1.0e-6,
    1.0e-3,
    0.5,
    1,
    3.0,
    600_000,
    999_999.0,
    1.0e6,
    1.0e9,
    -1.0e-320,
    -1.0e6
  ]

  defp extreme, do: StreamData.member_of(@extremes)

  defp node_gen(i) do
    StreamData.fixed_map(%{
      width: StreamData.one_of([StreamData.constant(nil), extreme()]),
      height: StreamData.one_of([StreamData.constant(nil), extreme()]),
      weight: extreme(),
      churn: StreamData.one_of([StreamData.constant(nil), extreme()])
    })
    |> StreamData.map(fn attrs ->
      {"n#{i}", attrs |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()}
    end)
  end

  defp graph_gen do
    StreamData.bind(StreamData.integer(1..6), fn n ->
      StreamData.tuple({
        StreamData.fixed_list(Enum.map(1..n, &node_gen/1)),
        StreamData.list_of(
          StreamData.tuple({StreamData.integer(1..n), StreamData.integer(1..n), extreme()}),
          max_length: 8
        )
      })
    end)
  end

  defp opts_gen do
    StreamData.fixed_map(%{
      ideal_length: extreme(),
      gravity: extreme(),
      padding: extreme(),
      node_sep: extreme(),
      layer_sep: extreme(),
      level_sep: extreme(),
      sibling_sep: extreme(),
      inner_padding: extreme(),
      header_height: extreme(),
      width: extreme(),
      height: extreme(),
      seed_a: StreamData.tuple({extreme(), extreme()}),
      seed_b: StreamData.tuple({extreme(), extreme()})
    })
  end

  defp tagged?({:ok, _}), do: true
  defp tagged?({:error, _}), do: true
  defp tagged?(_other), do: false

  test "treemap weights 1.0 and 1.0e-320 lay out and render without raising" do
    {:ok, g} = Graph.from_spec(nodes: [{"a", weight: 1.0}, {"b", weight: 1.0e-320}])
    assert {:ok, result} = Graph.layout(g, :treemap)
    assert {:ok, _svg} = SVG.render(result)
  end

  test "force rejects a subnormal ideal_length with a tagged error" do
    {:ok, g} = Graph.from_spec(nodes: ["a", "b"])
    seeds = %{"a" => {0.0, 0.0}, "b" => {10.0, 0.0}}

    assert {:error, {:invalid_option, :ideal_length, 1.0e-320}} =
             Graph.layout(g, :force, ideal_length: 1.0e-320, initial_positions: seeds)
  end

  test "subnormal positive dimensions and edge weights are rejected before arithmetic" do
    assert {:error, {:invalid_dimension, :width, 1.0e-320}} =
             AB.Graph.Node.new("a", width: 1.0e-320)

    assert {:error, {:invalid_weight, 1.0e-320}} = AB.Graph.Edge.new("a", "b", weight: 1.0e-320)
  end

  test "subnormal magnitudes in non-negative metrics are flushed to zero" do
    assert {:ok, +0.0} = Budget.bounded_float(1.0e-320, 0, 1.0, :bad)
    assert {:ok, +0.0} = Budget.bounded_float(-1.0e-320, -1.0, 1.0, :bad)
    assert {:ok, 1.0e-10} = Budget.bounded_float(1.0e-10, 0, 1.0, :bad)
    assert {:error, :bad} = Budget.positive_float(1.0e-320, 1.0, :bad)
    assert {:ok, 1.0e-6} = Budget.positive_float(1.0e-6, 1.0, :bad)
  end

  test "bounded_float rejects a bignum within a range starting at a subnormal" do
    huge = Integer.pow(2, 1024)

    assert {:error, :bad} = Budget.bounded_float(huge, 1.0e-320, huge, :bad)
  end

  test "positive_float rejects a bignum even when the upper bound admits it" do
    huge = Integer.pow(2, 1024)

    assert {:error, :bad} = Budget.positive_float(huge, huge, :bad)
  end

  property "bounded_float rejects oversized integers even when the bounds admit them" do
    check all(
            exponent <- StreamData.integer(1024..4096),
            factor <- StreamData.integer(1..100)
          ) do
      huge = factor * Integer.pow(2, exponent)

      assert {:error, :bad} = Budget.bounded_float(huge, 1.0e-320, huge, :bad)
      assert {:error, :bad} = Budget.bounded_float(-huge, -huge, -1.0e-320, :bad)
    end
  end

  property "accepted finite extremes never raise in any layout, and every success renders" do
    check all({node_specs, edge_specs} <- graph_gen(), opts <- opts_gen(), max_runs: 60) do
      edges = for {s, t, w} <- edge_specs, do: {"n#{s}", "n#{t}", weight: w}

      case Graph.from_spec(nodes: node_specs, edges: edges) do
        {:ok, graph} ->
          base = [
            initial_positions: %{"n1" => opts.seed_a, "n2" => opts.seed_b},
            iterations: 5
          ]

          extra = opts |> Map.drop([:seed_a, :seed_b]) |> Map.to_list()

          for engine <- @engines, layout_opts <- [base, base ++ extra] do
            outcome = Graph.layout(graph, engine, layout_opts)
            assert tagged?(outcome)

            with {:ok, result} <- outcome do
              assert {:ok, svg} = SVG.render(result, max_svg_bytes: 64 * 1024 * 1024)
              assert {_doc, []} = :xmerl_scan.string(:binary.bin_to_list(svg), quiet: true)
            end
          end

        {:error, _reason} ->
          :ok
      end
    end
  end
end
