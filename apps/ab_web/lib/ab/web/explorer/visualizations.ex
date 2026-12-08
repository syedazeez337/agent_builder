defmodule AB.Web.Explorer.Visualizations do
  @moduledoc """
  Deterministic SVG visualization builders for Rung 24, backed by `AB.Graph.Runner`.

  Builds:
  * Call graph explorer (with focus mode and expand-on-click)
  * Module dependency graph (clustered by umbrella app)
  * Application and supervision tree from indexed code
  * Live BEAM process and supervision tree of the running or connected node
  * Impact view (transitive callers reachable from a component)
  * Git churn heatmap and size treemap
  * Diff-in-context for agent changes
  """

  alias AB.Graph
  alias AB.Graph.Runner
  alias AB.Index
  alias AB.Source.{HTML, Lexer}
  alias AB.Web.Explorer.Workspace

  @type view_kind ::
          :call_graph
          | :module_deps
          | :supervision_static
          | :supervision_live
          | :impact
          | :churn_treemap
          | :diff_context

  @type rendered_view :: %{
          kind: view_kind(),
          title: String.t(),
          svg: String.t(),
          links: [%{id: String.t(), label: String.t(), href: String.t()}],
          extra_html: String.t() | nil
        }

  @doc "Builds a deterministic visualization view for `index`."
  @spec build(Index.t(), view_kind(), keyword()) :: {:ok, rendered_view()} | {:error, term()}
  def build(%Index{} = index, :call_graph, opts) do
    focus = Keyword.get(opts, :focus)
    expanded = MapSet.new(Keyword.get(opts, :expanded, []))
    limit = Keyword.get(opts, :limit, 40)

    selected_edges =
      if is_binary(focus) and focus != "" do
        frontier = MapSet.put(expanded, focus)

        index.graph.call_edges
        |> Enum.filter(fn e ->
          is_binary(e.to) and (MapSet.member?(frontier, e.from) or MapSet.member?(frontier, e.to))
        end)
        |> Enum.take(limit)
      else
        index.graph.call_edges
        |> Enum.filter(&is_binary(&1.to))
        |> Enum.take(limit)
      end

    node_ids =
      selected_edges
      |> Enum.flat_map(fn e -> [e.from, e.to] end)
      |> then(fn ids ->
        if is_binary(focus) and focus != "", do: [focus | ids], else: ids
      end)
      |> Enum.uniq()
      |> Enum.sort()

    nodes = Enum.map(node_ids, &%{id: &1, label: short_label(&1)})
    edges = Enum.map(selected_edges, &{&1.from, &1.to})

    render_graph_view(
      :call_graph,
      "Call Graph Explorer",
      %{nodes: ensure_non_empty(nodes, "empty", "No call edges"), edges: edges},
      :layered,
      component_links(node_ids)
    )
  end

  def build(%Index{} = index, :module_deps, opts) do
    limit = Keyword.get(opts, :limit, 60)

    mod_edges =
      index.graph.module_edges
      |> Enum.filter(&(is_binary(&1.to) and &1.from != &1.to))
      |> Enum.take(limit)

    mod_ids =
      mod_edges
      |> Enum.flat_map(&[&1.from, &1.to])
      |> Enum.uniq()
      |> Enum.sort()

    {nodes, clusters} =
      Enum.reduce(mod_ids, {[], MapSet.new()}, fn mod_id, {n_acc, c_acc} ->
        app =
          case Index.get_component(index, mod_id) do
            {:ok, %{app: a}} when is_binary(a) -> a
            _ -> nil
          end

        node =
          if app do
            %{id: mod_id, label: mod_id, cluster: app}
          else
            %{id: mod_id, label: mod_id}
          end

        next_c = if app, do: MapSet.put(c_acc, app), else: c_acc
        {[node | n_acc], next_c}
      end)

    cluster_specs = clusters |> MapSet.to_list() |> Enum.sort() |> Enum.map(&%{id: &1, label: &1})
    edges = Enum.map(mod_edges, &{&1.from, &1.to})

    render_graph_view(
      :module_deps,
      "Module Dependency Graph",
      %{
        nodes: ensure_non_empty(Enum.reverse(nodes), "no_modules", "No module dependencies"),
        edges: edges,
        clusters: cluster_specs
      },
      :layered,
      component_links(mod_ids)
    )
  end

  def build(%Index{} = index, :supervision_static, _opts) do
    supervisors = Index.list_components(index, kind: :supervisor)
    workers = Index.list_components(index, kind: :gen_server)

    root = %{id: "app_root", label: Path.basename(index.root)}

    sup_nodes = Enum.map(supervisors, &%{id: &1.id, label: &1.name})
    worker_nodes = Enum.map(workers, &%{id: &1.id, label: &1.name})

    sup_edges = Enum.map(supervisors, &{"app_root", &1.id})

    worker_edges =
      case supervisors do
        [first | _] -> Enum.map(workers, &{first.id, &1.id})
        [] -> Enum.map(workers, &{"app_root", &1.id})
      end

    all_nodes = [root | sup_nodes ++ worker_nodes] |> Enum.uniq_by(& &1.id)
    links = component_links(Enum.map(supervisors ++ workers, & &1.id))

    render_graph_view(
      :supervision_static,
      "Application & Supervision Tree (Static)",
      %{nodes: all_nodes, edges: Enum.uniq(sup_edges ++ worker_edges)},
      :tidy_tree,
      links
    )
  end

  def build(%Index{}, :supervision_live, opts) do
    target_node = Keyword.get(opts, :node, node())
    {:ok, %{nodes: nodes, edges: edges}} = Workspace.live_supervision_snapshot(target_node)

    render_graph_view(
      :supervision_live,
      "Live BEAM Supervision Tree (#{target_node})",
      %{nodes: nodes, edges: edges},
      :tidy_tree,
      []
    )
  end

  def build(%Index{} = index, :impact, opts) do
    target =
      Keyword.get(opts, :focus) ||
        index
        |> Index.list_components(callable_only: true)
        |> List.first()
        |> then(&(&1 && &1.id))

    if is_binary(target) do
      impacted = Index.impact(index, target)
      all_ids = Enum.uniq([target | impacted]) |> Enum.sort()
      id_set = MapSet.new(all_ids)

      edges =
        index.graph.call_edges
        |> Enum.filter(&(MapSet.member?(id_set, &1.from) and MapSet.member?(id_set, &1.to)))
        |> Enum.map(&{&1.from, &1.to})
        |> Enum.uniq()

      nodes = Enum.map(all_ids, &%{id: &1, label: short_label(&1)})

      render_graph_view(
        :impact,
        "Impact View (#{target})",
        %{nodes: nodes, edges: edges},
        :layered,
        component_links(all_ids)
      )
    else
      render_graph_view(
        :impact,
        "Impact View",
        %{nodes: [%{id: "none", label: "No component selected"}], edges: []},
        :layered,
        []
      )
    end
  end

  def build(%Index{} = index, :churn_treemap, opts) do
    churn_map =
      case Keyword.get(opts, :churn) do
        map when is_map(map) ->
          map

        _ ->
          case Workspace.git_churn(index.root) do
            {:ok, map} -> map
            _ -> %{}
          end
      end

    files = Index.list_files(index) |> Enum.take(60)

    nodes =
      files
      |> Enum.map(fn rel_path ->
        comps = Index.list_components(index, path: rel_path)
        line_count = comps |> Enum.map(& &1.end_line) |> Enum.max(fn -> 10 end)
        commits = Map.get(churn_map, rel_path, 1)
        weight = max(line_count * commits, 1) * 1.0
        %{id: rel_path, label: "#{Path.basename(rel_path)} (#{commits}c)", weight: weight}
      end)

    render_graph_view(
      :churn_treemap,
      "Git Churn Heatmap & Size Treemap",
      %{nodes: ensure_non_empty(nodes, "empty", "No files"), edges: []},
      :treemap,
      []
    )
  end

  def build(%Index{} = index, :diff_context, opts) do
    diff_text =
      case Keyword.get(opts, :diff) do
        text when is_binary(text) ->
          text

        _ ->
          case Workspace.git_diff(index.root) do
            {:ok, text} -> text
            _ -> ""
          end
      end

    diff_lines =
      if diff_text == "" do
        ["No uncommitted diff in workspace."]
      else
        String.split(diff_text, ["\r\n", "\n"])
      end

    highlighted =
      diff_lines
      |> Enum.take(400)
      |> Enum.map(fn line ->
        tokens = Lexer.tokenize_line(line, :diff)
        "<div class=\"diff-line\">" <> HTML.render_tokens(tokens) <> "</div>"
      end)
      |> IO.iodata_to_binary()

    # Also find any files mentioned in diff headers (+++ b/path) to link their components
    changed_paths =
      diff_lines
      |> Enum.flat_map(fn
        "+++ b/" <> path -> [String.trim(path)]
        _ -> []
      end)
      |> Enum.uniq()

    affected_ids =
      changed_paths
      |> Enum.flat_map(fn path ->
        index |> Index.list_components(path: path) |> Enum.map(& &1.id)
      end)
      |> Enum.uniq()

    render_graph_view(
      :diff_context,
      "Diff-in-Context",
      %{
        nodes:
          ensure_non_empty(
            Enum.map(affected_ids, &%{id: &1, label: short_label(&1)}),
            "clean",
            "Working tree clean"
          ),
        edges: []
      },
      :layered,
      component_links(affected_ids),
      highlighted
    )
  end

  defp render_graph_view(kind, title, spec, engine, links, extra_html \\ nil) do
    with {:ok, graph} <- Graph.from_spec(spec),
         {:ok, svg} <- Runner.render_svg(graph, engine, timeout: 5_000) do
      {:ok,
       %{
         kind: kind,
         title: title,
         svg: svg,
         links: links,
         extra_html: extra_html
       }}
    end
  end

  defp ensure_non_empty([], id, label), do: [%{id: id, label: label}]
  defp ensure_non_empty(nodes, _id, _label), do: nodes

  defp component_links(ids) do
    Enum.map(ids, fn id ->
      %{
        id: id,
        label: id,
        href: "/explorer?component=" <> URI.encode_www_form(id)
      }
    end)
  end

  defp short_label(id) do
    case String.split(id, ".") do
      parts when length(parts) > 2 -> Enum.take(parts, -2) |> Enum.join(".")
      _ -> id
    end
  end
end
