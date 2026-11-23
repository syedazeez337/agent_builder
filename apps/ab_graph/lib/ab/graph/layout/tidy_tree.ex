defmodule AB.Graph.Layout.TidyTree do
  @moduledoc """
  Iterative O(N) Reingold-Tilford tidy tree layout for supervision and module trees.

  Uses reverse-BFS bottom-up contour packing and forward-BFS top-down coordinate
  accumulation so call stack depth stays O(1) even on deep chains. Enforces
  `AB.Graph.Budget.max_depth` and normalizes canvas bounds after edge routing.
  """

  @behaviour AB.Graph.Layout

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Clustering
  alias AB.Graph.Geometry
  alias AB.Graph.Label
  alias AB.Graph.Layout
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result
  alias AB.Graph.Routing

  @directions [:top_to_bottom, :bottom_to_top, :left_to_right, :right_to_left]
  @routing_styles [:orthogonal, :bezier, :straight]
  @max_spacing 10_000.0

  @doc "Runs the tidy tree layout with default options."
  @spec layout(Graph.t()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph), do: layout(graph, [])

  @doc """
  Computes a deterministic tidy tree layout for `graph`.

  Options:

    * `:root` - explicit root node id, or `nil` (default) to auto-detect roots
    * `:direction` - `:top_to_bottom` (default), `:bottom_to_top`,
      `:left_to_right`, `:right_to_left`
    * `:level_sep` - spacing between adjacent tree depths (default `56.0`)
    * `:sibling_sep` - spacing between adjacent sibling leaves (default `20.0`)
    * `:subtree_sep` - spacing between adjacent subtrees (default `32.0`)
    * `:padding` - outer diagram margin (default `24.0`)
    * `:cluster_padding` - inner padding for cluster boxes (default `16.0`)
    * `:cluster_header` - top label band for cluster boxes (default `22.0`)
    * `:edge_routing` - `:orthogonal` (default), `:bezier`, `:straight`
    * `:allow_cycles` - boolean, default `false`
    * `:allow_dag` - boolean, default `true`
    * `:budget` / `:max_depth` - enforces maximum tree depth (default `512`)
  """
  @impl AB.Graph.Layout
  @spec layout(Graph.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph, opts) do
    Layout.checked(graph, opts, fn budget ->
      with {:ok, config} <- parse_opts(opts, budget),
           :ok <- validate_root(graph, config.root) do
        do_layout(graph, config)
      end
    end)
  end

  defp do_layout(graph, config) do
    nodes = Graph.nodes(graph)

    if nodes == [] do
      {:ok,
       %Result{
         layout: :tidy_tree,
         width: config.padding * 2.0,
         height: config.padding * 2.0,
         nodes: [],
         edges: [],
         clusters: [],
         meta: %{direction: config.direction, roots: [], max_depth: 0}
       }}
    else
      edges = Graph.edges(graph)

      with :ok <- check_tree_constraints(nodes, edges, config),
           {:ok, forest} <- build_spanning_forest(nodes, edges, config.root, config.max_depth) do
        horizontal? = config.direction in [:left_to_right, :right_to_left]

        real_sizes =
          Map.new(nodes, fn node ->
            {w, h} = Label.measure_node(node)
            {node.id, {w, h}}
          end)

        layout_sizes =
          Map.new(real_sizes, fn {id, {w, h}} ->
            if horizontal?, do: {id, {h, w}}, else: {id, {w, h}}
          end)

        x_map = layout_forest_iterative(forest, layout_sizes, config)

        y_by_depth =
          compute_depth_ys(forest.depth_map, layout_sizes, forest.max_depth, config.level_sep)

        coords =
          Map.new(nodes, fn node ->
            cx = Map.fetch!(x_map, node.id)
            cy = Map.fetch!(y_by_depth, Map.fetch!(forest.depth_map, node.id))
            {node.id, {cx, cy}}
          end)

        transformed = transform_coords(coords, config.direction)

        positioned_nodes =
          Enum.map(nodes, fn node ->
            {cx, cy} = Map.fetch!(transformed, node.id)
            {w, h} = Map.fetch!(real_sizes, node.id)

            %PositionedNode{
              id: node.id,
              label: node.label,
              x: cx - w / 2.0,
              y: cy - h / 2.0,
              width: w,
              height: h,
              kind: node.kind,
              cluster: node.cluster,
              weight: node.weight,
              churn: node.churn,
              href: node.href,
              meta: node.meta
            }
          end)

        with clusters when is_list(clusters) <-
               Clustering.compute_boxes(
                 graph.clusters,
                 positioned_nodes,
                 cluster_padding: config.cluster_padding,
                 cluster_header: config.cluster_header
               ) do
          node_map = Map.new(positioned_nodes, fn node -> {node.id, node} end)

          routed_edges =
            Routing.route_edges(
              edges,
              node_map,
              style: config.edge_routing,
              direction: config.direction
            )

          raw_result = %Result{
            layout: :tidy_tree,
            width: 0.0,
            height: 0.0,
            nodes: positioned_nodes,
            edges: routed_edges,
            clusters: clusters,
            meta: %{direction: config.direction, roots: forest.roots, max_depth: forest.max_depth}
          }

          normalize_result_bounds(raw_result, config.padding)
        end
      end
    end
  end

  defp normalize_result_bounds(%Result{} = result, padding) do
    node_rects = Enum.map(result.nodes, &PositionedNode.rect/1)
    cluster_rects = Enum.map(result.clusters, &PositionedCluster.rect/1)
    edge_rects = Routing.edge_bounds(result.edges)
    bounds = Geometry.bounds_of_rects(node_rects ++ cluster_rects ++ edge_rects)
    dx = padding - bounds.x
    dy = padding - bounds.y

    with {:ok, shifted} <- Result.translate(result, dx, dy) do
      total_w = Float.round(bounds.width + padding * 2.0, 2)
      total_h = Float.round(bounds.height + padding * 2.0, 2)
      {:ok, %{shifted | width: total_w, height: total_h}}
    end
  end

  defp check_tree_constraints(nodes, edges, config) do
    with :ok <- check_dag_constraint(edges, config.allow_dag) do
      if config.allow_cycles do
        :ok
      else
        detect_cycle(nodes, edges)
      end
    end
  end

  defp check_dag_constraint(_edges, true), do: :ok

  defp check_dag_constraint(edges, false) do
    parents =
      Enum.reduce(edges, %{}, fn edge, acc ->
        if edge.source == edge.target do
          acc
        else
          Map.update(acc, edge.target, MapSet.new([edge.source]), &MapSet.put(&1, edge.source))
        end
      end)

    multi =
      parents
      |> Enum.filter(fn {_id, set} -> MapSet.size(set) > 1 end)
      |> Enum.map(fn {id, _set} -> id end)
      |> Enum.sort()

    case multi do
      [] -> :ok
      [first | _] -> {:error, {:multiple_parents, first}}
    end
  end

  defp detect_cycle(nodes, edges) do
    case Enum.find(edges, fn edge -> edge.source == edge.target end) do
      %{source: id} ->
        {:error, {:cycle_detected, [id]}}

      nil ->
        out_adj =
          Enum.reduce(edges, %{}, fn edge, acc ->
            Map.update(acc, edge.source, [edge.target], fn list -> [edge.target | list] end)
          end)
          |> Map.new(fn {u, vs} -> {u, vs |> Enum.uniq() |> Enum.sort()} end)

        ids = Enum.map(nodes, fn node -> node.id end)
        check_cycles_loop(ids, out_adj, %{})
    end
  end

  defp check_cycles_loop([], _out_adj, _state), do: :ok

  defp check_cycles_loop([id | rest], out_adj, state) do
    if Map.has_key?(state, id) do
      check_cycles_loop(rest, out_adj, state)
    else
      case dfs_cycle([{:enter, id}], out_adj, state) do
        {:ok, next_state} -> check_cycles_loop(rest, out_adj, next_state)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp dfs_cycle([], _out_adj, state), do: {:ok, state}

  defp dfs_cycle([{:exit, u} | stack], out_adj, state) do
    dfs_cycle(stack, out_adj, Map.put(state, u, :done))
  end

  defp dfs_cycle([{:enter, u} | stack], out_adj, state) do
    case Map.get(state, u) do
      nil ->
        neighbors = Map.get(out_adj, u, [])
        next_stack = [{:neighbors, u, neighbors}, {:exit, u} | stack]
        dfs_cycle(next_stack, out_adj, Map.put(state, u, :visiting))

      _other ->
        dfs_cycle(stack, out_adj, state)
    end
  end

  defp dfs_cycle([{:neighbors, _u, []} | stack], out_adj, state) do
    dfs_cycle(stack, out_adj, state)
  end

  defp dfs_cycle([{:neighbors, u, [v | rest]} | stack], out_adj, state) do
    case Map.get(state, v) do
      :visiting ->
        {:error, {:cycle_detected, [u, v]}}

      :done ->
        dfs_cycle([{:neighbors, u, rest} | stack], out_adj, state)

      nil ->
        dfs_cycle([{:enter, v}, {:neighbors, u, rest} | stack], out_adj, state)
    end
  end

  defp build_spanning_forest(nodes, edges, explicit_root, max_depth) do
    node_ids = Enum.map(nodes, fn node -> node.id end)

    out_adj =
      Enum.reduce(edges, %{}, fn edge, acc ->
        if edge.source == edge.target do
          acc
        else
          Map.update(acc, edge.source, [edge.target], fn list -> [edge.target | list] end)
        end
      end)
      |> Map.new(fn {u, vs} -> {u, vs |> Enum.uniq() |> Enum.sort()} end)

    in_deg =
      Enum.reduce(edges, Map.new(node_ids, &{&1, 0}), fn edge, acc ->
        if edge.source == edge.target do
          acc
        else
          Map.update!(acc, edge.target, &(&1 + 1))
        end
      end)

    zero_in = Enum.filter(node_ids, fn id -> Map.fetch!(in_deg, id) == 0 end)

    candidate_roots =
      case explicit_root do
        nil -> zero_in ++ node_ids
        root -> [root | Enum.reject(zero_in ++ node_ids, &(&1 == root))]
      end
      |> Enum.uniq()

    init = {[], MapSet.new(), %{}, %{}, %{}, []}

    {roots_rev, _vis, cmap, pmap, dmap, order_rev} =
      Enum.reduce(candidate_roots, init, fn root, {roots, vis, cm, pm, dm, ord} ->
        if MapSet.member?(vis, root) do
          {roots, vis, cm, pm, dm, ord}
        else
          q = :queue.from_list([{root, 0}])
          vis1 = MapSet.put(vis, root)
          dm1 = Map.put(dm, root, 0)

          {vis2, cm2, pm2, dm2, ord2} =
            bfs_tree(q, out_adj, vis1, cm, pm, dm1, ord)

          {[root | roots], vis2, cm2, pm2, dm2, ord2}
        end
      end)

    observed_depth = dmap |> Map.values() |> Enum.max(fn -> 0 end)

    if observed_depth > max_depth do
      {:error, {:budget_exceeded, :max_depth, observed_depth, max_depth}}
    else
      {:ok,
       %{
         roots: Enum.reverse(roots_rev),
         children_map: cmap,
         parent_map: pmap,
         depth_map: dmap,
         bfs_order: Enum.reverse(order_rev),
         max_depth: observed_depth
       }}
    end
  end

  defp bfs_tree(queue, out_adj, visited, cmap, pmap, dmap, order_rev) do
    case :queue.out(queue) do
      {:empty, _} ->
        {visited, cmap, pmap, dmap, order_rev}

      {{:value, {u, depth}}, rest_q} ->
        neighbors = Map.get(out_adj, u, [])

        init_step = {rest_q, visited, pmap, dmap, []}

        {next_q, next_vis, next_pm, next_dm, added_rev} =
          Enum.reduce(neighbors, init_step, fn v, {q, vis, pm, dm, added} ->
            if MapSet.member?(vis, v) do
              {q, vis, pm, dm, added}
            else
              {
                :queue.in({v, depth + 1}, q),
                MapSet.put(vis, v),
                Map.put(pm, v, u),
                Map.put(dm, v, depth + 1),
                [v | added]
              }
            end
          end)

        next_cmap = Map.put(cmap, u, Enum.reverse(added_rev))
        bfs_tree(next_q, out_adj, next_vis, next_cmap, next_pm, next_dm, [u | order_rev])
    end
  end

  # Reverse BFS is a strict bottom-up postorder, avoiding recursion depth limits.
  defp layout_forest_iterative(forest, sizes, config) do
    postorder = Enum.reverse(forest.bfs_order)

    {contours, rel_x} =
      Enum.reduce(postorder, {%{}, %{}}, fn id, {cmap, rx_map} ->
        {w, _h} = Map.fetch!(sizes, id)
        half = w / 2.0

        case Map.get(forest.children_map, id, []) do
          [] ->
            contour = %{id: id, left_c: [-half], right_c: [half], height: 1}
            {Map.put(cmap, id, contour), rx_map}

          child_ids ->
            child_contours = Enum.map(child_ids, &Map.fetch!(cmap, &1))

            {placed, group_left, group_right, group_h, last_x} =
              combine_siblings(child_contours, config.sibling_sep, config.subtree_sep)

            mid = last_x / 2.0

            next_rx =
              Enum.reduce(placed, rx_map, fn {cid, delta}, acc ->
                Map.put(acc, cid, delta - mid)
              end)

            [gl_head | gl_tail] = group_left
            [gr_head | gr_tail] = group_right

            parent_contour = %{
              id: id,
              left_c: [-half, gl_head - mid + half | gl_tail],
              right_c: [half, gr_head - mid - half | gr_tail],
              height: group_h + 1
            }

            cleaned_cmap = Map.drop(cmap, child_ids)
            {Map.put(cleaned_cmap, id, parent_contour), next_rx}
        end
      end)

    root_rel_x = place_forest_roots(forest.roots, contours, rel_x, config.subtree_sep)

    # Forward BFS is a strict top-down preorder for accumulating absolute x positions.
    Enum.reduce(forest.bfs_order, %{}, fn id, x_map ->
      parent_x =
        case Map.get(forest.parent_map, id) do
          nil -> 0.0
          pid -> Map.fetch!(x_map, pid)
        end

      Map.put(x_map, id, parent_x + Map.get(root_rel_x, id, 0.0))
    end)
  end

  defp place_forest_roots([single], _contours, rel_x, _sep) do
    Map.put(rel_x, single, 0.0)
  end

  defp place_forest_roots(roots, contours, rel_x, subtree_sep) do
    root_contours = Enum.map(roots, &Map.fetch!(contours, &1))
    {placed, _gl, _gr, _gh, last_x} = combine_siblings(root_contours, subtree_sep, subtree_sep)
    mid = last_x / 2.0

    Enum.reduce(placed, rel_x, fn {rid, delta}, acc ->
      Map.put(acc, rid, delta - mid)
    end)
  end

  defp combine_siblings([first | rest], sibling_sep, subtree_sep) do
    init = {[{first.id, 0.0}], first.left_c, first.right_c, first.height, 0.0}

    {placed_rev, gl, gr, gh, last_x} =
      Enum.reduce(rest, init, fn child, {placed, g_left, g_right, g_h, _prev_x} ->
        sep = if g_h == 1 and child.height == 1, do: sibling_sep, else: subtree_sep
        delta = min_separation(g_right, child.left_c, sep)
        new_left = merge_left(g_left, g_h, child.left_c, child.height, delta)
        new_right = merge_right(g_right, g_h, child.right_c, child.height, delta)
        {[{child.id, delta} | placed], new_left, new_right, max(g_h, child.height), delta}
      end)

    {Enum.reverse(placed_rev), gl, gr, gh, last_x}
  end

  defp min_separation([a0 | a_rest], [b0 | b_rest], sep) do
    initial_delta = a0 + sep - b0
    walk_separation(a_rest, b_rest, a0, b0, sep, initial_delta)
  end

  defp walk_separation([], _bs, _acc_a, _acc_b, _sep, delta), do: delta
  defp walk_separation(_as, [], _acc_a, _acc_b, _sep, delta), do: delta

  defp walk_separation([da | a_rest], [db | b_rest], acc_a, acc_b, sep, delta) do
    next_a = acc_a + da
    next_b = acc_b + db
    needed = next_a + sep - next_b
    walk_separation(a_rest, b_rest, next_a, next_b, sep, max(delta, needed))
  end

  defp merge_left(a_left, h_a, _b_left, h_b, _delta) when h_a >= h_b, do: a_left

  defp merge_left(a_left, _h_a, b_left, _h_b, delta) do
    splice_left(a_left, b_left, 0.0, 0.0, delta)
  end

  defp splice_left([], [hb | tb], acc_a, acc_b, delta) do
    [delta + acc_b + hb - acc_a | tb]
  end

  defp splice_left([da | a_rest], [db | b_rest], acc_a, acc_b, delta) do
    [da | splice_left(a_rest, b_rest, acc_a + da, acc_b + db, delta)]
  end

  defp merge_right(_a_right, h_a, [b0 | b_rest], h_b, delta) when h_b >= h_a do
    [b0 + delta | b_rest]
  end

  defp merge_right(a_right, _h_a, [b0 | b_rest], _h_b, delta) do
    splice_right(a_right, [b0 + delta | b_rest], 0.0, 0.0)
  end

  defp splice_right([ha | ta], [], acc_a, acc_b) do
    [acc_a + ha - acc_b | ta]
  end

  defp splice_right([da | a_rest], [db | b_rest], acc_a, acc_b) do
    [db | splice_right(a_rest, b_rest, acc_a + da, acc_b + db)]
  end

  defp compute_depth_ys(depth_map, layout_sizes, max_depth, level_sep) do
    by_depth =
      Enum.group_by(depth_map, fn {_id, d} -> d end, fn {id, _d} -> id end)

    {y_map, _cursor} =
      Enum.reduce(0..max_depth//1, {%{}, 0.0}, fn d, {acc, cursor} ->
        ids = Map.get(by_depth, d, [])

        row_h =
          ids
          |> Enum.map(fn id -> elem(Map.fetch!(layout_sizes, id), 1) end)
          |> Enum.max(fn -> 32.0 end)

        cy = cursor + row_h / 2.0
        {Map.put(acc, d, cy), cursor + row_h + level_sep}
      end)

    y_map
  end

  defp transform_coords(coords, :top_to_bottom), do: coords

  defp transform_coords(coords, :bottom_to_top) do
    Map.new(coords, fn {id, {x, y}} -> {id, {x, -y}} end)
  end

  defp transform_coords(coords, :left_to_right) do
    Map.new(coords, fn {id, {x, y}} -> {id, {y, x}} end)
  end

  defp transform_coords(coords, :right_to_left) do
    Map.new(coords, fn {id, {x, y}} -> {id, {-y, x}} end)
  end

  defp validate_root(_graph, nil), do: :ok

  defp validate_root(graph, root) do
    if Map.has_key?(graph.nodes, root) do
      :ok
    else
      {:error, {:unknown_root, root}}
    end
  end

  defp parse_opts(opts, budget) do
    with {:ok, root} <- validate_root_opt(Keyword.get(opts, :root)),
         {:ok, direction} <-
           validate_enum(:direction, Keyword.get(opts, :direction, :top_to_bottom), @directions),
         {:ok, level_sep} <- validate_pos_num(:level_sep, Keyword.get(opts, :level_sep, 56.0)),
         {:ok, sibling_sep} <-
           validate_pos_num(:sibling_sep, Keyword.get(opts, :sibling_sep, 20.0)),
         {:ok, subtree_sep} <-
           validate_pos_num(:subtree_sep, Keyword.get(opts, :subtree_sep, 32.0)),
         {:ok, padding} <- validate_non_neg_num(:padding, Keyword.get(opts, :padding, 24.0)),
         {:ok, cluster_padding} <-
           validate_non_neg_num(:cluster_padding, Keyword.get(opts, :cluster_padding, 16.0)),
         {:ok, cluster_header} <-
           validate_non_neg_num(:cluster_header, Keyword.get(opts, :cluster_header, 22.0)),
         {:ok, edge_routing} <-
           validate_enum(
             :edge_routing,
             Keyword.get(opts, :edge_routing, :orthogonal),
             @routing_styles
           ),
         {:ok, allow_cycles} <-
           validate_bool(:allow_cycles, Keyword.get(opts, :allow_cycles, false)),
         {:ok, allow_dag} <- validate_bool(:allow_dag, Keyword.get(opts, :allow_dag, true)) do
      {:ok,
       %{
         root: root,
         direction: direction,
         level_sep: level_sep,
         sibling_sep: sibling_sep,
         subtree_sep: subtree_sep,
         padding: padding,
         cluster_padding: cluster_padding,
         cluster_header: cluster_header,
         edge_routing: edge_routing,
         allow_cycles: allow_cycles,
         allow_dag: allow_dag,
         max_depth: budget.max_depth
       }}
    end
  end

  defp validate_root_opt(nil), do: {:ok, nil}
  defp validate_root_opt(r) when is_binary(r) and byte_size(r) > 0, do: {:ok, r}
  defp validate_root_opt(other), do: {:error, {:invalid_option, :root, other}}

  defp validate_enum(key, value, allowed) do
    if value in allowed, do: {:ok, value}, else: {:error, {:invalid_option, key, value}}
  end

  defp validate_pos_num(key, val) do
    Budget.positive_float(val, @max_spacing, {:invalid_option, key, val})
  end

  defp validate_non_neg_num(key, val) do
    Budget.bounded_float(val, 0, @max_spacing, {:invalid_option, key, val})
  end

  defp validate_bool(_key, val) when is_boolean(val), do: {:ok, val}
  defp validate_bool(key, val), do: {:error, {:invalid_option, key, val}}
end
