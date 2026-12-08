defmodule AB.Index.Graph do
  @moduledoc """
  Call graph and module dependency graph resolution with `:digraph_utils`
  strongly connected component (SCC) collapse and transitive impact analysis.
  """

  alias AB.Index.{Component, Edge}

  @type resolved :: %{
          call_edges: [Edge.t()],
          module_edges: [Edge.t()],
          callees_by_caller: %{String.t() => [String.t()]},
          callers_by_callee: %{String.t() => [String.t()]},
          dynamic_callers_by_module: %{String.t() => [String.t()]},
          sccs: [[String.t()]]
        }

  @doc """
  Resolves raw call sites across all parsed files against the known component
  table, keeping unresolved dynamic edges and computing SCCs via `:digraph_utils`.
  """
  @spec resolve(%{String.t() => Component.t()}, [map()], [Edge.t()]) :: resolved()
  def resolve(components, raw_calls, base_edges \\ [])
      when is_map(components) and is_list(raw_calls) and is_list(base_edges) do
    callable_ids =
      components
      |> Enum.filter(fn {_id, comp} -> comp.callable? end)
      |> MapSet.new(fn {id, _} -> id end)

    {call_edges, dynamic_map} =
      Enum.reduce(raw_calls, {[], %{}}, fn call, {edge_acc, dyn_acc} ->
        case resolve_raw_call(call, components, callable_ids) do
          {:resolved, target_id, kind, confidence} ->
            edge = %Edge{
              from: call.caller,
              to: target_id,
              kind: kind,
              confidence: confidence,
              source: source_for_caller(components, call.caller),
              line: call.line,
              path: call.path
            }

            {[edge | edge_acc], dyn_acc}

          :dynamic ->
            edge = %Edge{
              from: call.caller,
              to: nil,
              kind: :dynamic,
              confidence: :unresolved,
              source: source_for_caller(components, call.caller),
              line: call.line,
              path: call.path
            }

            next_dyn =
              Map.update(dyn_acc, call.caller_module, MapSet.new([call.caller]), fn set ->
                MapSet.put(set, call.caller)
              end)

            {[edge | edge_acc], next_dyn}

          :unresolved_external ->
            {edge_acc, dyn_acc}
        end
      end)

    unique_call_edges = Enum.uniq(call_edges)

    {callees_by_caller, callers_by_callee} =
      Enum.reduce(unique_call_edges, {%{}, %{}}, fn
        %Edge{from: from, to: to}, {out_acc, in_acc} when is_binary(to) ->
          next_out = Map.update(out_acc, from, MapSet.new([to]), &MapSet.put(&1, to))
          next_in = Map.update(in_acc, to, MapSet.new([from]), &MapSet.put(&1, from))
          {next_out, next_in}

        _, acc ->
          acc
      end)

    callees_sorted =
      Map.new(callees_by_caller, fn {k, set} -> {k, set |> MapSet.to_list() |> Enum.sort()} end)

    callers_sorted =
      Map.new(callers_by_callee, fn {k, set} -> {k, set |> MapSet.to_list() |> Enum.sort()} end)

    dynamic_sorted =
      Map.new(dynamic_map, fn {k, set} -> {k, set |> MapSet.to_list() |> Enum.sort()} end)

    module_edges = build_module_edges(unique_call_edges, base_edges, components)
    sccs = strongly_connected_components(MapSet.to_list(callable_ids), callees_sorted)

    %{
      call_edges: unique_call_edges,
      module_edges: module_edges,
      callees_by_caller: callees_sorted,
      callers_by_callee: callers_sorted,
      dynamic_callers_by_module: dynamic_sorted,
      sccs: sccs
    }
  end

  @doc """
  Computes strongly connected components of a directed graph using `:digraph_utils`,
  returned in reverse-topological (callees-before-callers) order.
  """
  @spec strongly_connected_components([String.t()], %{String.t() => [String.t()]}) :: [
          [String.t()]
        ]
  def strongly_connected_components(nodes, adjacency) do
    g = :digraph.new()

    try do
      Enum.each(nodes, &:digraph.add_vertex(g, &1))

      Enum.each(adjacency, fn {from, targets} ->
        Enum.each(targets, fn to ->
          if from != to do
            :digraph.add_vertex(g, from)
            :digraph.add_vertex(g, to)
            :digraph.add_edge(g, from, to)
          end
        end)
      end)

      # Condensation DAG: if A calls B (edge A -> B), topsort puts A before B,
      # so reversing puts callees (B) before callers (A) for bottom-up summarization.
      condensation = :digraph_utils.condensation(g)

      try do
        condensation
        |> :digraph_utils.topsort()
        |> Enum.reverse()
        |> Enum.map(&Enum.sort/1)
      after
        :digraph.delete(condensation)
      end
    after
      :digraph.delete(g)
    end
  end

  @doc """
  Computes transitive callers (impact set) reachable from `symbol_id` up to `max_depth`.
  """
  @spec impact(%{String.t() => [String.t()]}, String.t(), pos_integer()) :: [String.t()]
  def impact(callers_by_callee, symbol_id, max_depth \\ 8)
      when is_map(callers_by_callee) and is_binary(symbol_id) do
    do_impact([{symbol_id, 0}], MapSet.new([symbol_id]), callers_by_callee, max_depth)
    |> MapSet.delete(symbol_id)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp do_impact([], visited, _callers, _max_depth), do: visited

  defp do_impact([{_node, depth} | rest], visited, callers, max_depth) when depth >= max_depth do
    do_impact(rest, visited, callers, max_depth)
  end

  defp do_impact([{node, depth} | rest], visited, callers, max_depth) do
    next_callers =
      callers
      |> Map.get(node, [])
      |> Enum.reject(&MapSet.member?(visited, &1))

    next_visited = Enum.reduce(next_callers, visited, &MapSet.put(&2, &1))
    next_queue = rest ++ Enum.map(next_callers, &{&1, depth + 1})
    do_impact(next_queue, next_visited, callers, max_depth)
  end

  defp resolve_raw_call(%{kind: :dynamic}, _components, _callable_ids), do: :dynamic

  defp resolve_raw_call(
         %{kind: :remote_elixir, module: mod, name: name, arity: arity},
         components,
         callable_ids
       ) do
    target = Component.callable_id(:elixir, mod, name, arity)

    if MapSet.member?(callable_ids, target) do
      {:resolved, target, edge_kind(components, target), :high}
    else
      :unresolved_external
    end
  end

  defp resolve_raw_call(
         %{kind: :remote_erlang, module: mod, name: name, arity: arity},
         components,
         callable_ids
       ) do
    target = Component.callable_id(:erlang, mod, name, arity)

    if MapSet.member?(callable_ids, target) do
      {:resolved, target, edge_kind(components, target), :high}
    else
      :unresolved_external
    end
  end

  defp resolve_raw_call(
         %{kind: :local, caller_module: mod, name: name, arity: arity, imports: imports},
         components,
         callable_ids
       ) do
    local_target = Component.callable_id(:elixir, mod, name, arity)

    cond do
      MapSet.member?(callable_ids, local_target) ->
        {:resolved, local_target, edge_kind(components, local_target), :high}

      true ->
        imported =
          Enum.find_value(imports, fn imp_mod ->
            candidate = Component.callable_id(:elixir, imp_mod, name, arity)
            if MapSet.member?(callable_ids, candidate), do: candidate, else: nil
          end)

        if imported do
          {:resolved, imported, edge_kind(components, imported), :high}
        else
          :unresolved_external
        end
    end
  end

  defp resolve_raw_call(_other, _components, _callable_ids), do: :unresolved_external

  defp edge_kind(components, target_id) do
    case Map.get(components, target_id) do
      %Component{kind: :macro} -> :macro_call
      _ -> :call
    end
  end

  defp source_for_caller(components, caller_id) do
    case Map.get(components, caller_id) do
      %Component{source: src} -> src
      _ -> :ast
    end
  end

  defp build_module_edges(call_edges, base_edges, components) do
    derived =
      for %Edge{from: from, to: to, source: src, line: line, path: path} <- call_edges,
          is_binary(to),
          from_comp = Map.get(components, from),
          to_comp = Map.get(components, to),
          from_comp != nil and to_comp != nil and from_comp.module != to_comp.module do
        %Edge{
          from: from_comp.module,
          to: to_comp.module,
          kind: :module_dep,
          confidence: :high,
          source: src,
          line: line,
          path: path
        }
      end

    Enum.uniq(base_edges ++ derived)
  end
end
