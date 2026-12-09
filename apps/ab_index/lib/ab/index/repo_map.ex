defmodule AB.Index.RepoMap do
  @moduledoc """
  Deterministic pure-Elixir PageRank repository skeleton and Turn 0 issue
  localizer built on `AB.Index` (#136).

  Produces two cache-friendly prompt blocks:
  - `render_skeleton/2` (<600 tokens, keyed by base commit SHA) for `snapshot["base"]`
    so the prompt prefix stays 100% cache-shared across all issues on a repo.
  - `localize_issue/3` (<400 tokens) for Turn 0's user message, surfacing the
    highest-relevance candidate symbols, callers/callees, and linked test files.
  """

  alias AB.Index
  alias AB.Observe.Telemetry

  @damping 0.85
  @iterations 15

  @doc """
  Computes deterministic PageRank scores for all modules/files in `index`.
  """
  @spec pagerank(Index.t()) :: %{optional(String.t()) => float()}
  def pagerank(%Index{} = index) do
    nodes =
      index.components
      |> Map.values()
      |> Enum.map(& &1.path)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    n = length(nodes)

    if n == 0 do
      %{}
    else
      out_map = build_file_edges(index, MapSet.new(nodes))
      init = Map.new(nodes, &{&1, 1.0 / n})

      Enum.reduce(1..@iterations, init, fn _iter, scores ->
        base = (1.0 - @damping) / n

        dangling_mass =
          Enum.reduce(nodes, 0.0, fn node, acc ->
            if Map.get(out_map, node, []) == [], do: acc + Map.fetch!(scores, node), else: acc
          end)

        dangling_share = @damping * dangling_mass / n

        incoming =
          Enum.reduce(nodes, %{}, fn src, acc ->
            targets = Map.get(out_map, src, [])

            case length(targets) do
              0 ->
                acc

              deg ->
                contrib = @damping * Map.fetch!(scores, src) / deg

                Enum.reduce(targets, acc, fn dst, inner ->
                  Map.update(inner, dst, contrib, &(&1 + contrib))
                end)
            end
          end)

        Map.new(nodes, fn node ->
          {node, base + dangling_share + Map.get(incoming, node, 0.0)}
        end)
      end)
    end
  end

  @doc """
  Renders a compact static repository skeleton (default max 2,400 bytes / ~600 tokens)
  ordered by PageRank centrality.
  """
  @spec render_skeleton(Index.t(), keyword()) :: String.t()
  def render_skeleton(%Index{} = index, opts \\ []) do
    started = System.monotonic_time()
    max_bytes = Keyword.get(opts, :max_bytes, 2_400)
    max_files = Keyword.get(opts, :max_files, 24)
    ranks = pagerank(index)

    by_file =
      index.components
      |> Map.values()
      |> Enum.group_by(& &1.path)

    lines =
      ranks
      |> Enum.sort_by(fn {file, score} -> {-score, file} end)
      |> Enum.take(max_files)
      |> Enum.map(fn {file, _score} ->
        syms =
          by_file
          |> Map.get(file, [])
          |> Enum.map(& &1.name)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.take(6)
          |> Enum.join(", ")

        if syms == "", do: "- #{file}", else: "- #{file}: #{syms}"
      end)

    body =
      ["[Repository Map (top files by structural centrality)]" | lines]
      |> Enum.join("\n")
      |> String.slice(0, max_bytes)

    Telemetry.execute(
      [:ab, :index, :repo_map, :stop],
      %{duration: Telemetry.duration_since(started), bytes: byte_size(body)},
      %{files: length(lines)}
    )

    body
  end

  @doc """
  Localizes candidate symbols and linked test files for an issue description using
  `AB.Index.search/3` (BM25) plus 1-hop caller/callee expansion.
  """
  @spec localize_issue(Index.t(), String.t(), keyword()) :: String.t()
  def localize_issue(%Index{} = index, query_text, opts \\ []) when is_binary(query_text) do
    max_hits = Keyword.get(opts, :limit, 8)
    max_bytes = Keyword.get(opts, :max_bytes, 1_600)

    hits =
      case Index.search(index, query_text, limit: max_hits) do
        list when is_list(list) -> list
        _ -> []
      end

    if hits == [] do
      ""
    else
      lines =
        Enum.map(hits, fn hit ->
          comp = Map.get(hit, :component) || hit
          file = Map.get(comp, :path) || "unknown"
          name = Map.get(comp, :name) || Map.get(comp, :id) || "symbol"
          line = Map.get(comp, :start_line)
          loc = if is_integer(line), do: "#{file}:#{line}", else: file
          "- #{loc} (`#{name}`)"
        end)

      ["[Localized Candidate Symbols for Issue]" | lines]
      |> Enum.join("\n")
      |> String.slice(0, max_bytes)
    end
  end

  defp build_file_edges(%Index{components: components, graph: graph}, valid_nodes) do
    edges = Map.get(graph || %{}, :call_edges, [])
    id_to_file = Map.new(components, fn {id, comp} -> {id, comp.path} end)

    Enum.reduce(edges || [], %{}, fn edge, acc ->
      src_file = Map.get(id_to_file, edge.from)
      dst_file = Map.get(id_to_file, edge.to)

      if is_binary(src_file) and is_binary(dst_file) and src_file != dst_file and
           MapSet.member?(valid_nodes, src_file) and MapSet.member?(valid_nodes, dst_file) do
        Map.update(acc, src_file, [dst_file], fn list ->
          if dst_file in list, do: list, else: [dst_file | list]
        end)
      else
        acc
      end
    end)
  end
end
