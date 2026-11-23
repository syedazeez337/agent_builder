defmodule AB.Graph.PublicApiPropertyTest do
  @moduledoc false
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Graph
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.View

  @modules [
    AB.Graph,
    AB.Graph.Budget,
    AB.Graph.Cluster,
    AB.Graph.Clustering,
    AB.Graph.Edge,
    AB.Graph.Geometry,
    AB.Graph.Label,
    AB.Graph.Layout,
    AB.Graph.Layout.Force,
    AB.Graph.Layout.Layered,
    AB.Graph.Layout.PositionedCluster,
    AB.Graph.Layout.PositionedNode,
    AB.Graph.Layout.Result,
    AB.Graph.Layout.RoutedEdge,
    AB.Graph.Layout.TidyTree,
    AB.Graph.Layout.Treemap,
    AB.Graph.Node,
    AB.Graph.Routing,
    AB.Graph.Runner,
    AB.Graph.SVG,
    AB.Graph.Telemetry,
    AB.Graph.View
  ]

  # Process-starting entry points and OTP callbacks are not plain data functions.
  @excluded [
    start_link: 0,
    start_link: 1,
    init: 1,
    handle_call: 3,
    handle_cast: 2,
    handle_info: 2,
    terminate: 2,
    child_spec: 1,
    behaviour_info: 1
  ]

  @functions (for mod <- @modules,
                  {fun, arity} <- mod.__info__(:functions),
                  not String.starts_with?(Atom.to_string(fun), "__"),
                  {fun, arity} not in @excluded do
                {mod, fun, arity}
              end)

  defp sample_graph do
    {:ok, g} =
      Graph.from_spec(
        clusters: ["c"],
        nodes: [{"a", cluster: "c"}, "b"],
        edges: [{"a", "b", label: "x"}]
      )

    g
  end

  defp arg_gen do
    graph = sample_graph()
    {:ok, view} = View.new(graph)
    {:ok, result} = Graph.layout(graph, :layered)

    StreamData.one_of([
      StreamData.term(),
      StreamData.member_of([
        graph,
        view,
        result,
        "a",
        "c",
        "",
        :layered,
        :force,
        :treemap,
        :tidy_tree,
        :both,
        [],
        %{},
        [timeout: 0],
        [max_nodes: -1],
        [budget: :bad],
        %Graph{nodes: [], edges: nil},
        %Result{layout: :x, width: :w, height: 1, nodes: nil},
        %PositionedNode{id: 1, label: nil, x: :x, y: nil, width: -1, height: "h"},
        %{x: "x", y: 1, width: 1, height: 1},
        {1.0, :y},
        [{1.0, 2.0}, {:a, :b}],
        MapSet.new(["a"]),
        1..3,
        %{"a" => {0.0, 0.0}},
        %{"a" => graph},
        1.0e-320,
        -1,
        Integer.pow(10, 400),
        fn -> :ok end,
        fn _a, _b, _c -> raise "hook" end
      ])
    ])
  end

  for {mod, fun, arity} <- @functions do
    property "#{inspect(mod)}.#{fun}/#{arity} never raises on arbitrary input" do
      mod = unquote(mod)
      fun = unquote(fun)
      arity = unquote(arity)

      check all(args <- StreamData.list_of(arg_gen(), length: arity), max_runs: 25) do
        try do
          apply(mod, fun, args)
        rescue
          error ->
            flunk(
              "#{inspect(mod)}.#{fun}/#{arity} raised #{inspect(error.__struct__)}: " <>
                "#{Exception.message(error)}\nargs: #{inspect(args, limit: 8)}"
            )
        end
      end
    end
  end
end
