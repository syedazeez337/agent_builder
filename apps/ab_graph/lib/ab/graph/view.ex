defmodule AB.Graph.View do
  @moduledoc """
  Incremental expand, collapse and focus state over an `AB.Graph`.

  Projection builds each adjacency index once per call instead of scanning the
  edge list per visible node. It also sorts visible nodes and aggregate groups and
  walks cluster ancestors, so its cost is not strictly linear. Visibility
  provenance is tracked explicitly:

    * In `:subset` mode (created with `visible: [ids]` or `focus: id`), initial
      `base_nodes` stay visible across collapses, and each active expansion records
      its `{direction, depth}` so toggling a node twice restores the exact prior
      visible set.
    * In `:all` mode (default `visible: :all`), collapsing a node hides exclusive
      descendants with multi-source BFS from anchors and records exactly which
      nodes that collapse hid. Expanding the node again restores them, so a
      toggle pair is an exact inverse, and nested collapses unwind in reverse.

  View fields are opaque: build and change views only through this module.

  Cluster collapse allocates collision-free summary node IDs and unambiguous
  percent-encoded aggregate edge IDs keyed by structured `{source, target}`
  tuples, preserving member node and edge IDs in metadata for explorer navigation.

  Layout stability:

    * `:force` warm-starts surviving nodes from `pinned_positions`.
    * `:layered`, `:tidy_tree` and `:treemap` recompute deterministically from
      canonical ID ordering on each projected subgraph.
  """

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Edge
  alias AB.Graph.Geometry
  alias AB.Graph.Layout
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Node

  @enforce_keys [:graph]
  defstruct [
    :graph,
    mode: :all,
    base_nodes: MapSet.new(),
    expansions: %{},
    hidden_nodes: MapSet.new(),
    visible_nodes: MapSet.new(),
    expanded_nodes: MapSet.new(),
    collapsed_clusters: MapSet.new(),
    focus_node: nil,
    pinned_positions: %{},
    collapse_log: %{},
    meta: %{}
  ]

  @typedoc "Incremental view state wrapping a source graph."
  @type t :: %__MODULE__{
          graph: Graph.t(),
          mode: :all | :subset,
          base_nodes: MapSet.t(String.t()),
          expansions: %{optional(String.t()) => %{direction: direction(), depth: pos_integer()}},
          hidden_nodes: MapSet.t(String.t()),
          visible_nodes: MapSet.t(String.t()),
          expanded_nodes: MapSet.t(String.t()),
          collapsed_clusters: MapSet.t(String.t()),
          focus_node: String.t() | nil,
          pinned_positions: %{optional(String.t()) => Geometry.point()},
          collapse_log: %{
            optional(String.t()) =>
              %{hidden: MapSet.t(String.t()), expanded: MapSet.t(String.t())}
              | %{direction: direction(), depth: pos_integer()}
          },
          meta: map()
        }

  defguardp is_plain_map(m) when is_map(m) and not is_map_key(m, :__struct__)

  defguardp is_view(v)
            when is_struct(v, __MODULE__) and is_struct(:erlang.map_get(:graph, v), Graph) and
                   is_plain_map(:erlang.map_get(:nodes, :erlang.map_get(:graph, v))) and
                   is_plain_map(:erlang.map_get(:edges, :erlang.map_get(:graph, v))) and
                   is_plain_map(:erlang.map_get(:clusters, :erlang.map_get(:graph, v))) and
                   is_plain_map(:erlang.map_get(:expansions, v)) and
                   is_plain_map(:erlang.map_get(:pinned_positions, v)) and
                   is_plain_map(:erlang.map_get(:collapse_log, v)) and
                   is_struct(:erlang.map_get(:base_nodes, v), MapSet) and
                   is_struct(:erlang.map_get(:hidden_nodes, v), MapSet) and
                   is_struct(:erlang.map_get(:visible_nodes, v), MapSet) and
                   is_struct(:erlang.map_get(:expanded_nodes, v), MapSet) and
                   is_struct(:erlang.map_get(:collapsed_clusters, v), MapSet)

  @typedoc "Neighborhood traversal direction."
  @type direction :: :both | :out | :in

  @doc """
  Creates an incremental view over `graph`.

  Options:

    * `:visible` - `:all` (default) or a list of initially visible base node ids
    * `:focus` - optional node id to focus on (reveals its `:depth`-hop neighborhood)
    * `:depth` - non-negative integer hop depth when `:focus` is set (default `1`)
    * `:direction` - `:both` (default), `:out` or `:in` when `:focus` is set
    * `:collapsed_clusters` - list of cluster ids to start collapsed (default `[]`)
  """
  @spec new(Graph.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def new(graph, opts \\ [])

  def new(%Graph{} = graph, opts) when is_list(opts) do
    raw_collapsed = Keyword.get(opts, :collapsed_clusters, [])

    with :ok <- check_keyword(opts),
         :ok <- Graph.validate(graph),
         {:ok, collapsed} <- validate_cluster_ids(graph, raw_collapsed),
         {:ok, direction} <- validate_direction(Keyword.get(opts, :direction, :both)),
         {:ok, depth} <- validate_non_neg_int(:depth, Keyword.get(opts, :depth, 1)),
         {:ok, view} <- init_view(graph, opts, collapsed, direction, depth) do
      {:ok, view}
    end
  end

  def new(%Graph{}, opts), do: {:error, {:invalid_options, opts}}
  def new(other, _opts), do: {:error, {:invalid_graph, other}}

  @doc """
  Expands `node_id` to reveal neighbors up to `:depth` hops in `:direction`.

  In `:all` mode, re-expanding a collapsed node restores only the nodes that
  collapse hid.
  """
  @spec expand_node(t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def expand_node(view, node_id, opts \\ [])

  def expand_node(view, node_id, opts) when is_view(view) and is_list(opts) do
    expand(view, node_id, opts, false)
  end

  def expand_node(view, node_id, opts), do: invalid(:expand_node, {view, node_id, opts})

  defp expand(view, node_id, opts, restore?) do
    with :ok <- check_keyword(opts),
         :ok <- ensure_node_exists(view.graph, node_id),
         {:ok, direction} <- validate_direction(Keyword.get(opts, :direction, :both)),
         {:ok, depth} <- validate_pos_int(:depth, Keyword.get(opts, :depth, 1)) do
      case view.mode do
        :subset ->
          {previous, log} =
            Map.pop(view.collapse_log, node_id, %{direction: direction, depth: depth})

          expansion =
            if restore? do
              previous
            else
              %{
                direction: Keyword.get(opts, :direction, previous.direction),
                depth: Keyword.get(opts, :depth, previous.depth)
              }
            end

          next_exp = Map.put(view.expansions, node_id, expansion)

          next_base =
            if MapSet.member?(view.visible_nodes, node_id) do
              view.base_nodes
            else
              MapSet.put(view.base_nodes, node_id)
            end

          {:ok,
           recompute_subset(%{
             view
             | base_nodes: next_base,
               expansions: next_exp,
               collapse_log: log
           })}

        :all ->
          {logged, log} = Map.pop(view.collapse_log, node_id)

          {reached, restored_expansions} =
            case logged do
              nil ->
                {view.graph |> build_adj(direction) |> k_hop_with_adj(node_id, depth),
                 MapSet.new()}

              %{hidden: hidden, expanded: expanded} ->
                {MapSet.put(hidden, node_id), expanded}
            end

          next_hidden = MapSet.difference(view.hidden_nodes, reached)
          next_visible = MapSet.union(view.visible_nodes, reached)

          next_expanded =
            view.expanded_nodes
            |> MapSet.union(restored_expansions)
            |> MapSet.put(node_id)

          {:ok,
           %{
             view
             | hidden_nodes: next_hidden,
               visible_nodes: next_visible,
               expanded_nodes: next_expanded,
               collapse_log: log
           }}
      end
    end
  end

  @doc """
  Collapses nodes reached through `node_id`, keeping `node_id` and base nodes visible.

  In `:subset` mode, saves the removed expansion for re-expansion. Descendant
  expansions stay dormant until their owners are reachable from `base_nodes`.
  In `:all` mode, hides descendants that no other visible
  anchor reaches, using two breadth-first passes over a prebuilt adjacency index.
  """
  @spec collapse_node(t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def collapse_node(view, node_id, opts \\ [])

  def collapse_node(view, node_id, opts) when is_view(view) and is_list(opts) do
    with :ok <- check_keyword(opts),
         :ok <- ensure_node_exists(view.graph, node_id),
         {:ok, direction} <- validate_direction(Keyword.get(opts, :direction, :out)) do
      case view.mode do
        :subset ->
          {removed, next_exp} = Map.pop(view.expansions, node_id)

          log =
            if removed, do: Map.put(view.collapse_log, node_id, removed), else: view.collapse_log

          {:ok, recompute_subset(%{view | expansions: next_exp, collapse_log: log})}

        :all ->
          collapse_all_mode(view, node_id, direction)
      end
    end
  end

  def collapse_node(view, node_id, opts), do: invalid(:collapse_node, {view, node_id, opts})

  @doc "Toggles expansion state of `node_id`."
  @spec toggle_node(t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def toggle_node(view, node_id, opts \\ [])

  def toggle_node(view, node_id, opts) when is_view(view) and is_list(opts) do
    with :ok <- ensure_node_exists(view.graph, node_id) do
      if MapSet.member?(view.expanded_nodes, node_id) do
        collapse_node(view, node_id, opts)
      else
        expand(view, node_id, opts, true)
      end
    end
  end

  def toggle_node(view, node_id, opts), do: invalid(:toggle_node, {view, node_id, opts})

  @doc "Collapses `cluster_id` into a collision-free summary node in the projected graph."
  @spec collapse_cluster(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def collapse_cluster(view, cluster_id) when is_view(view) do
    with :ok <- ensure_cluster_exists(view.graph, cluster_id) do
      {:ok, %{view | collapsed_clusters: MapSet.put(view.collapsed_clusters, cluster_id)}}
    end
  end

  def collapse_cluster(view, cluster_id), do: invalid(:collapse_cluster, {view, cluster_id})

  @doc "Expands a collapsed cluster back into its member nodes."
  @spec expand_cluster(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def expand_cluster(view, cluster_id) when is_view(view) do
    with :ok <- ensure_cluster_exists(view.graph, cluster_id) do
      {:ok, %{view | collapsed_clusters: MapSet.delete(view.collapsed_clusters, cluster_id)}}
    end
  end

  def expand_cluster(view, cluster_id), do: invalid(:expand_cluster, {view, cluster_id})

  @doc "Toggles the collapsed state of `cluster_id`."
  @spec toggle_cluster(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def toggle_cluster(view, cluster_id) when is_view(view) do
    with :ok <- ensure_cluster_exists(view.graph, cluster_id) do
      if MapSet.member?(view.collapsed_clusters, cluster_id) do
        expand_cluster(view, cluster_id)
      else
        collapse_cluster(view, cluster_id)
      end
    end
  end

  def toggle_cluster(view, cluster_id), do: invalid(:toggle_cluster, {view, cluster_id})

  @doc "Enters focus mode around `node_id`, showing nodes within `:depth` hops."
  @spec focus(t(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def focus(view, node_id, opts \\ [])

  def focus(view, node_id, opts) when is_view(view) and is_list(opts) do
    with :ok <- check_keyword(opts),
         :ok <- ensure_node_exists(view.graph, node_id),
         {:ok, direction} <- validate_direction(Keyword.get(opts, :direction, :both)),
         {:ok, depth} <- validate_non_neg_int(:depth, Keyword.get(opts, :depth, 1)) do
      expansions =
        if depth > 0, do: %{node_id => %{direction: direction, depth: depth}}, else: %{}

      next = %{
        view
        | mode: :subset,
          base_nodes: MapSet.new([node_id]),
          expansions: expansions,
          hidden_nodes: MapSet.new(),
          focus_node: node_id,
          collapse_log: %{}
      }

      {:ok, recompute_subset(next)}
    end
  end

  def focus(view, node_id, opts), do: invalid(:focus, {view, node_id, opts})

  @doc "Reveals every node and expands every collapsed cluster."
  @spec expand_all(t()) :: t() | {:error, term()}
  def expand_all(view) when is_view(view) do
    all_ids = view.graph.nodes |> Map.keys() |> MapSet.new()

    %{
      view
      | mode: :all,
        base_nodes: MapSet.new(),
        expansions: %{},
        hidden_nodes: MapSet.new(),
        visible_nodes: all_ids,
        expanded_nodes: all_ids,
        collapsed_clusters: MapSet.new(),
        collapse_log: %{}
    }
  end

  def expand_all(view), do: invalid(:expand_all, view)

  @doc "Returns the sorted list of currently visible source node ids."
  @spec visible_node_ids(t()) :: [String.t()] | {:error, term()}
  def visible_node_ids(view) when is_view(view) do
    view.visible_nodes |> MapSet.to_list() |> Enum.sort()
  end

  def visible_node_ids(view), do: invalid(:visible_node_ids, view)

  @doc """
  Projects `view` into an `AB.Graph`.

  Adjacency is built once per call. Collapsed clusters are replaced with
  collision-free `:cluster_summary` nodes recorded under
  `projected.meta[:summary_nodes]` (`%{cluster_id => node_id}`). Summary weights
  are capped at `AB.Graph.Budget.max_weight/0`, and summary labels and generated
  IDs stay within the label and ID budgets (long IDs fall back to a hashed,
  still collision-free form). Cross-cluster edges are grouped by structured
  `{source, target}` endpoints and assigned collision-free aggregate edge IDs.
  The projected graph always passes `AB.Graph.validate/2`.
  """
  @spec to_graph(t()) :: Graph.t() | {:error, term()}
  def to_graph(view) when is_view(view) do
    graph = view.graph
    cluster_owner = build_collapsed_owner_map(graph.clusters, view.collapsed_clusters)
    undirected_adj = build_undirected_neighbor_sets(graph)

    {visible_plain, collapsed_groups} =
      view.visible_nodes
      |> MapSet.to_list()
      |> Enum.sort()
      |> Enum.flat_map(fn id ->
        case Map.fetch(graph.nodes, id) do
          {:ok, node} -> [node]
          :error -> []
        end
      end)
      |> Enum.reduce({[], %{}}, fn node, {plain, groups} ->
        case collapsed_ancestor(node.cluster, cluster_owner) do
          nil ->
            {[node | plain], groups}

          collapsed_cid ->
            {plain, Map.update(groups, collapsed_cid, [node], fn list -> [node | list] end)}
        end
      end)

    reserved_node_ids = graph.nodes |> Map.keys() |> MapSet.new()

    {summary_id_by_cluster, _reserved} =
      collapsed_groups
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({%{}, reserved_node_ids}, fn cid, {id_map, res} ->
        sid = allocate_free_id(bounded_id("cluster:", cid, cid), res)
        {Map.put(id_map, cid, sid), MapSet.put(res, sid)}
      end)

    endpoint_map =
      Enum.reduce(collapsed_groups, %{}, fn {cid, members}, acc ->
        summary_id = Map.fetch!(summary_id_by_cluster, cid)
        Enum.reduce(members, acc, fn m, inner -> Map.put(inner, m.id, summary_id) end)
      end)

    plain_nodes =
      Map.new(visible_plain, fn node ->
        nb_set = Map.get(undirected_adj, node.id, MapSet.new())

        hidden_count =
          Enum.count(nb_set, fn nb -> not MapSet.member?(view.visible_nodes, nb) end)

        meta =
          node.meta
          |> Map.put(:entity_type, :node)
          |> Map.put(:hidden_neighbors, hidden_count)
          |> Map.put(:expanded, MapSet.member?(view.expanded_nodes, node.id))
          |> Map.put(:focused, view.focus_node == node.id)

        {node.id, %{node | meta: meta}}
      end)

    summary_nodes =
      Map.new(collapsed_groups, fn {cid, members} ->
        cluster = Map.fetch!(graph.clusters, cid)
        count = length(members)

        total_weight =
          members
          |> Enum.reduce(0.0, fn m, s -> s + m.weight end)
          |> min(Budget.max_weight())

        churn_vals = Enum.reject(Enum.map(members, & &1.churn), &is_nil/1)
        churn = if churn_vals == [], do: nil, else: Enum.max(churn_vals)

        summary_id = Map.fetch!(summary_id_by_cluster, cid)

        node = %Node{
          id: summary_id,
          label: bounded_label(cluster.label, " (#{count})"),
          kind: :cluster_summary,
          cluster: cluster.parent,
          weight: total_weight,
          churn: churn,
          meta: %{
            entity_type: :cluster_summary,
            collapsed_cluster: cid,
            collapsed_count: count,
            collapsed: true,
            member_ids: members |> Enum.map(& &1.id) |> Enum.sort()
          }
        }

        {summary_id, node}
      end)

    all_nodes = Map.merge(plain_nodes, summary_nodes)
    projected_edges = project_edges(graph, view.visible_nodes, endpoint_map)
    projected_clusters = project_clusters(graph.clusters, all_nodes, cluster_owner)

    projected_meta =
      graph.meta
      |> Map.put(:focus_node, view.focus_node)
      |> Map.put(:summary_nodes, summary_id_by_cluster)

    %Graph{
      nodes: all_nodes,
      edges: projected_edges,
      clusters: projected_clusters,
      meta: projected_meta
    }
  end

  def to_graph(view), do: invalid(:to_graph, view)

  @doc """
  Lays out the projected view and returns `{:ok, result, updated_view}`.

  For `:force`, surviving node centers from prior layouts are passed as
  `:initial_positions` warm starts unless explicitly overridden. Layered,
  tidy tree and treemap layouts recompute deterministically from canonical ID
  ordering.
  """
  @spec layout(t(), Layout.engine(), keyword()) :: {:ok, Result.t(), t()} | {:error, term()}
  def layout(view, engine, opts \\ [])

  def layout(view, engine, opts) when is_view(view) and is_list(opts) do
    projected = to_graph(view)

    warm_start? =
      engine == :force and not Keyword.has_key?(opts, :initial_positions) and
        map_size(view.pinned_positions) > 0

    effective_opts =
      if warm_start? do
        seeds = Map.take(view.pinned_positions, Map.keys(projected.nodes))
        Keyword.put(opts, :initial_positions, scale_warm_start(seeds))
      else
        opts
      end

    with {:ok, result} <- Layout.run(projected, engine, effective_opts) do
      new_pins =
        Map.new(result.nodes, fn node ->
          {node.id, Geometry.center(PositionedNode.rect(node))}
        end)

      updated = %{view | pinned_positions: Map.merge(view.pinned_positions, new_pins)}
      {:ok, result, updated}
    end
  end

  def layout(view, engine, opts), do: invalid(:layout, {view, engine, opts})

  defp scale_warm_start(seeds) do
    limit = Budget.max_coordinate()

    magnitude =
      Enum.reduce(seeds, limit, fn {_id, {x, y}}, acc -> max(acc, max(abs(x), abs(y))) end)

    if magnitude > limit do
      Map.new(seeds, fn {id, {x, y}} -> {id, {x / magnitude * limit, y / magnitude * limit}} end)
    else
      seeds
    end
  end

  defp invalid(fun, args), do: {:error, {:invalid_argument, fun, args}}

  defp check_keyword(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:invalid_options, opts}}
  end

  # Generated IDs must fit the ID budget with room for a "#n" collision suffix.
  # Over-long bases fall back to a portable hash of the full identity; the
  # reserved-set check in allocate_free_id/2 keeps the result collision-free.
  @id_suffix_room 16

  defp bounded_id(prefix, readable, identity) do
    candidate = prefix <> readable

    if byte_size(candidate) <= Budget.max_id_bytes() - @id_suffix_room do
      candidate
    else
      hash = :erlang.phash2(identity, 4_294_967_296)
      prefix <> "h" <> String.pad_leading(Integer.to_string(hash, 16), 8, "0")
    end
  end

  # Keeps whole graphemes of `label` so that label <> suffix fits the label budget.
  defp bounded_label(label, suffix) do
    room = Budget.max_label_bytes() - byte_size(suffix)

    if byte_size(label) <= room do
      label <> suffix
    else
      {kept, _size} =
        label
        |> String.graphemes()
        |> Enum.reduce_while({[], 0}, fn g, {acc, size} ->
          next = size + byte_size(g)
          if next <= room, do: {:cont, {[g | acc], next}}, else: {:halt, {acc, size}}
        end)

      (kept |> Enum.reverse() |> Enum.join()) <> suffix
    end
  end

  defp init_view(graph, opts, collapsed, direction, depth) do
    case Keyword.get(opts, :focus) do
      nil ->
        case Keyword.get(opts, :visible, :all) do
          :all ->
            all = graph.nodes |> Map.keys() |> MapSet.new()

            {:ok,
             %__MODULE__{
               graph: graph,
               mode: :all,
               visible_nodes: all,
               expanded_nodes: all,
               collapsed_clusters: collapsed
             }}

          ids when is_list(ids) ->
            with :ok <- ensure_nodes_exist(graph, ids) do
              base = MapSet.new(ids)

              {:ok,
               %__MODULE__{
                 graph: graph,
                 mode: :subset,
                 base_nodes: base,
                 expansions: %{},
                 visible_nodes: base,
                 expanded_nodes: MapSet.new(),
                 collapsed_clusters: collapsed
               }}
            end

          other ->
            {:error, {:invalid_option, :visible, other}}
        end

      focus_id ->
        with :ok <- ensure_node_exists(graph, focus_id) do
          expansions =
            if depth > 0, do: %{focus_id => %{direction: direction, depth: depth}}, else: %{}

          base = MapSet.new([focus_id])

          view =
            %__MODULE__{
              graph: graph,
              mode: :subset,
              base_nodes: base,
              expansions: expansions,
              collapsed_clusters: collapsed,
              focus_node: focus_id
            }
            |> recompute_subset()

          {:ok, view}
        end
    end
  end

  defp recompute_subset(%__MODULE__{graph: graph, base_nodes: base, expansions: exps} = view) do
    if map_size(exps) == 0 do
      %{view | visible_nodes: base, expanded_nodes: MapSet.new()}
    else
      adj_cache = build_all_dir_adj(graph)

      queue = :queue.from_list(MapSet.to_list(base))
      {visible, expanded} = reachable_expansions(queue, base, exps, adj_cache, MapSet.new())
      %{view | visible_nodes: visible, expanded_nodes: expanded}
    end
  end

  defp reachable_expansions(queue, visible, expansions, adj_cache, activated) do
    case :queue.out(queue) do
      {:empty, _queue} ->
        {visible, activated}

      {{:value, id}, rest} ->
        case Map.fetch(expansions, id) do
          :error ->
            reachable_expansions(rest, visible, expansions, adj_cache, activated)

          {:ok, %{direction: direction, depth: depth}} ->
            reached = k_hop_with_adj(Map.fetch!(adj_cache, direction), id, depth)
            discovered = MapSet.difference(reached, visible)
            queued = Enum.reduce(discovered, rest, &:queue.in/2)

            reachable_expansions(
              queued,
              MapSet.union(visible, discovered),
              expansions,
              adj_cache,
              MapSet.put(activated, id)
            )
        end
    end
  end

  # Two multi-source BFS passes over one adjacency index for collapsing in :all mode.
  defp collapse_all_mode(view, node_id, direction) do
    adj = build_adj(view.graph, direction)

    descendants =
      bfs_multi_allowed([node_id], adj, view.visible_nodes)
      |> MapSet.delete(node_id)

    anchors =
      view.visible_nodes
      |> MapSet.difference(descendants)
      |> MapSet.delete(node_id)
      |> MapSet.to_list()

    allowed_without_node = MapSet.delete(view.visible_nodes, node_id)

    kept_from_anchors =
      bfs_multi_allowed(anchors, adj, allowed_without_node)

    kept =
      kept_from_anchors
      |> MapSet.put(node_id)
      |> maybe_put(view.focus_node)

    next_visible = MapSet.intersection(view.visible_nodes, kept)
    newly_hidden = MapSet.difference(view.visible_nodes, next_visible)
    next_hidden = MapSet.union(view.hidden_nodes, newly_hidden)

    next_expanded =
      view.expanded_nodes
      |> MapSet.intersection(next_visible)
      |> MapSet.delete(node_id)

    # Record exactly what this collapse removed so re-expanding restores it.
    entry = %{
      hidden: MapSet.difference(newly_hidden, view.hidden_nodes),
      expanded: MapSet.difference(view.expanded_nodes, next_expanded)
    }

    {:ok,
     %{
       view
       | hidden_nodes: next_hidden,
         visible_nodes: next_visible,
         expanded_nodes: next_expanded,
         collapse_log: Map.update(view.collapse_log, node_id, entry, &merge_log(&1, entry))
     }}
  end

  defp merge_log(old, new) do
    %{
      hidden: MapSet.union(old.hidden, new.hidden),
      expanded: MapSet.union(old.expanded, new.expanded)
    }
  end

  defp k_hop_with_adj(adj, start_id, max_depth) do
    bfs_depth(:queue.from_list([{start_id, 0}]), adj, max_depth, MapSet.new([start_id]))
  end

  defp bfs_depth(queue, adj, max_depth, visited) do
    case :queue.out(queue) do
      {:empty, _} ->
        visited

      {{:value, {u, d}}, rest_q} ->
        if d >= max_depth do
          bfs_depth(rest_q, adj, max_depth, visited)
        else
          nbs = Map.get(adj, u, [])

          {next_q, next_vis} =
            Enum.reduce(nbs, {rest_q, visited}, fn v, {q, vis} ->
              if MapSet.member?(vis, v) do
                {q, vis}
              else
                {:queue.in({v, d + 1}, q), MapSet.put(vis, v)}
              end
            end)

          bfs_depth(next_q, adj, max_depth, next_vis)
        end
    end
  end

  defp bfs_multi_allowed([], _adj, _allowed), do: MapSet.new()

  defp bfs_multi_allowed(seeds, adj, allowed) do
    valid_seeds = Enum.filter(seeds, &MapSet.member?(allowed, &1))
    bfs_allowed(:queue.from_list(valid_seeds), adj, allowed, MapSet.new(valid_seeds))
  end

  defp bfs_allowed(queue, adj, allowed, visited) do
    case :queue.out(queue) do
      {:empty, _} ->
        visited

      {{:value, u}, rest_q} ->
        nbs = Map.get(adj, u, [])

        {next_q, next_vis} =
          Enum.reduce(nbs, {rest_q, visited}, fn v, {q, vis} ->
            if MapSet.member?(allowed, v) and not MapSet.member?(vis, v) do
              {:queue.in(v, q), MapSet.put(vis, v)}
            else
              {q, vis}
            end
          end)

        bfs_allowed(next_q, adj, allowed, next_vis)
    end
  end

  defp build_all_dir_adj(graph) do
    {out_m, in_m, both_m} =
      Enum.reduce(Map.values(graph.edges), {%{}, %{}, %{}}, fn edge, {om, im, bm} ->
        if edge.source == edge.target do
          {om, im, bm}
        else
          om2 = Map.update(om, edge.source, [edge.target], fn list -> [edge.target | list] end)
          im2 = Map.update(im, edge.target, [edge.source], fn list -> [edge.source | list] end)

          bm2 =
            bm
            |> Map.update(edge.source, [edge.target], fn list -> [edge.target | list] end)
            |> Map.update(edge.target, [edge.source], fn list -> [edge.source | list] end)

          {om2, im2, bm2}
        end
      end)

    %{out: out_m, in: in_m, both: both_m}
  end

  defp build_adj(graph, direction) do
    Enum.reduce(Map.values(graph.edges), %{}, fn edge, acc ->
      if edge.source == edge.target do
        acc
      else
        acc =
          if direction in [:both, :out] do
            Map.update(acc, edge.source, [edge.target], fn list -> [edge.target | list] end)
          else
            acc
          end

        if direction in [:both, :in] do
          Map.update(acc, edge.target, [edge.source], fn list -> [edge.source | list] end)
        else
          acc
        end
      end
    end)
  end

  defp build_undirected_neighbor_sets(graph) do
    Enum.reduce(Map.values(graph.edges), %{}, fn edge, acc ->
      if edge.source == edge.target do
        acc
      else
        acc
        |> Map.update(edge.source, MapSet.new([edge.target]), &MapSet.put(&1, edge.target))
        |> Map.update(edge.target, MapSet.new([edge.source]), &MapSet.put(&1, edge.source))
      end
    end)
  end

  # Maps every collapsed cluster and its descendants to the outermost collapsed ancestor.
  defp build_collapsed_owner_map(clusters, collapsed_set) do
    if MapSet.size(collapsed_set) == 0 do
      %{}
    else
      clusters
      |> Map.keys()
      |> Enum.reduce(%{}, fn cid, acc ->
        case outermost_collapsed(cid, clusters, collapsed_set, nil) do
          nil -> acc
          owner -> Map.put(acc, cid, owner)
        end
      end)
    end
  end

  defp outermost_collapsed(nil, _clusters, _collapsed, found), do: found

  defp outermost_collapsed(cid, clusters, collapsed, found) do
    next_found = if MapSet.member?(collapsed, cid), do: cid, else: found

    case Map.get(clusters, cid) do
      nil -> next_found
      cluster -> outermost_collapsed(cluster.parent, clusters, collapsed, next_found)
    end
  end

  defp collapsed_ancestor(nil, _owner_map), do: nil
  defp collapsed_ancestor(cid, owner_map), do: Map.get(owner_map, cid)

  defp project_edges(graph, visible_nodes, endpoint_map) do
    {direct, aggregated_groups} =
      graph.edges
      |> Map.values()
      |> Enum.reduce({%{}, %{}}, fn edge, {dir_acc, agg_acc} ->
        both_visible? =
          MapSet.member?(visible_nodes, edge.source) and
            MapSet.member?(visible_nodes, edge.target)

        if both_visible? do
          ms = Map.get(endpoint_map, edge.source, edge.source)
          mt = Map.get(endpoint_map, edge.target, edge.target)
          collapsed_endpoint? = ms != edge.source or mt != edge.target

          cond do
            collapsed_endpoint? and ms == mt ->
              {dir_acc, agg_acc}

            collapsed_endpoint? ->
              next_agg =
                Map.update(agg_acc, {ms, mt}, [edge], fn list -> [edge | list] end)

              {dir_acc, next_agg}

            true ->
              {Map.put(dir_acc, edge.id, edge), agg_acc}
          end
        else
          {dir_acc, agg_acc}
        end
      end)

    reserved_edge_ids = graph.edges |> Map.keys() |> MapSet.new()
    sorted_groups = Enum.sort_by(aggregated_groups, fn {pair, _g} -> pair end)

    {final_edges, _reserved} =
      Enum.reduce(sorted_groups, {direct, reserved_edge_ids}, fn {{ms, mt}, group}, {acc, res} ->
        sorted_group = Enum.sort_by(group, fn e -> e.id end)
        count = length(sorted_group)
        total_w = Enum.reduce(sorted_group, 0.0, fn e, s -> s + e.weight end)
        readable = encode_id_part(ms) <> "->" <> encode_id_part(mt)
        agg_id = allocate_free_id(bounded_id("agg:", readable, {ms, mt}), res)
        label = if count == 1, do: hd(sorted_group).label, else: "#{count}"

        agg_edge = %Edge{
          id: agg_id,
          source: ms,
          target: mt,
          label: label,
          kind: :aggregated,
          weight: min(total_w, Budget.max_edge_weight()),
          directed: Enum.any?(sorted_group, & &1.directed),
          meta: %{
            entity_type: :aggregated_edge,
            aggregated_count: count,
            source_endpoint: ms,
            target_endpoint: mt,
            edge_ids: Enum.map(sorted_group, & &1.id)
          }
        }

        {Map.put(acc, agg_id, agg_edge), MapSet.put(res, agg_id)}
      end)

    final_edges
  end

  defp encode_id_part(id) do
    URI.encode(id, &URI.char_unreserved?/1)
  end

  defp allocate_free_id(base, reserved) do
    if MapSet.member?(reserved, base) do
      find_free_suffix(base, reserved, 2)
    else
      base
    end
  end

  defp find_free_suffix(base, reserved, n) do
    candidate = "#{base}##{n}"

    if MapSet.member?(reserved, candidate) do
      find_free_suffix(base, reserved, n + 1)
    else
      candidate
    end
  end

  defp project_clusters(clusters, all_nodes, collapsed_owner) do
    used_direct =
      all_nodes
      |> Map.values()
      |> Enum.map(& &1.cluster)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    needed =
      Enum.reduce(used_direct, used_direct, fn cid, acc ->
        add_ancestors(cid, clusters, acc)
      end)

    clusters
    |> Enum.filter(fn {cid, _cluster} ->
      MapSet.member?(needed, cid) and not Map.has_key?(collapsed_owner, cid)
    end)
    |> Map.new()
  end

  defp add_ancestors(cid, clusters, acc) do
    case Map.get(clusters, cid) do
      %{parent: parent} when is_binary(parent) ->
        if MapSet.member?(acc, parent) do
          acc
        else
          add_ancestors(parent, clusters, MapSet.put(acc, parent))
        end

      _other ->
        acc
    end
  end

  defp maybe_put(set, nil), do: set
  defp maybe_put(set, value), do: MapSet.put(set, value)

  defp ensure_node_exists(graph, node_id) when is_binary(node_id) do
    if Map.has_key?(graph.nodes, node_id), do: :ok, else: {:error, {:unknown_node, node_id}}
  end

  defp ensure_node_exists(_graph, other), do: {:error, {:unknown_node, other}}

  defp ensure_nodes_exist(graph, ids) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case ensure_node_exists(graph, id) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ensure_cluster_exists(graph, cid) when is_binary(cid) do
    if Map.has_key?(graph.clusters, cid), do: :ok, else: {:error, {:unknown_cluster, cid}}
  end

  defp ensure_cluster_exists(_graph, other), do: {:error, {:unknown_cluster, other}}

  defp validate_cluster_ids(graph, ids) when is_list(ids) do
    Enum.reduce_while(ids, {:ok, MapSet.new()}, fn cid, {:ok, set} ->
      case ensure_cluster_exists(graph, cid) do
        :ok -> {:cont, {:ok, MapSet.put(set, cid)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_cluster_ids(_graph, other) do
    {:error, {:invalid_option, :collapsed_clusters, other}}
  end

  defp validate_direction(dir) when dir in [:both, :out, :in], do: {:ok, dir}
  defp validate_direction(other), do: {:error, {:invalid_option, :direction, other}}

  defp validate_non_neg_int(_key, n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp validate_non_neg_int(key, other), do: {:error, {:invalid_option, key, other}}

  defp validate_pos_int(_key, n) when is_integer(n) and n > 0, do: {:ok, n}
  defp validate_pos_int(key, other), do: {:error, {:invalid_option, key, other}}
end
