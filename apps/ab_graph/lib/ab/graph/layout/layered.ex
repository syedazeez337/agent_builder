defmodule AB.Graph.Layout.Layered do
  @moduledoc """
  Sugiyama layered layout engine for call graphs and module dependency graphs.

  Pipeline:

    1. Deterministic DFS cycle removal (reversing back-edges during layout while
       preserving original edge direction in the rendered output).
    2. Longest-path topological layering with reverse sink-pull compaction.
    3. Bounded dummy-node insertion for multi-layer edges, with side-channel
       fallback routing for edges denied dummy nodes.
    4. Barycenter crossing minimization retaining the lowest-crossing ordering
       found (including the initial ordering).
    5. Non-overlapping coordinate assignment with parent/child alignment.
    6. Direction transform, cluster box calculation, edge routing and
       post-routing canvas normalization so self-loops and edge labels stay inside
       the canvas.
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
  @routing_styles [:bezier, :polyline, :straight, :orthogonal]
  @dummy_width 8.0
  @max_spacing 10_000.0

  @doc "Runs the layered layout with default options."
  @spec layout(Graph.t()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph), do: layout(graph, [])

  @doc """
  Computes a deterministic Sugiyama layered layout for `graph`.

  Options:

    * `:direction` - `:top_to_bottom` (default), `:bottom_to_top`,
      `:left_to_right`, `:right_to_left`
    * `:layer_sep` - spacing between adjacent layers (default `64.0`)
    * `:node_sep` - spacing between adjacent nodes in a layer (default `28.0`)
    * `:padding` - outer margin around the diagram (default `24.0`)
    * `:cluster_padding` - inner padding for cluster boxes (default `16.0`)
    * `:cluster_header` - top label band for cluster boxes (default `22.0`)
    * `:crossing_sweeps` - number of down/up barycenter sweep pairs (default `4`)
    * `:edge_routing` - `:bezier` (default), `:polyline`, `:straight`, `:orthogonal`
    * `:max_dummy_nodes` - cap on inserted dummy bend nodes (default `6_000`).
      Edges beyond the cap use a straight-sided detour around intermediate rows.
    * `:budget` - optional `AB.Graph.Budget`
  """
  @impl AB.Graph.Layout
  @spec layout(Graph.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph, opts) do
    Layout.checked(graph, opts, fn budget ->
      with {:ok, config} <- parse_opts(opts, budget) do
        do_layout(graph, config)
      end
    end)
  end

  defp do_layout(graph, config) do
    nodes = Graph.nodes(graph)

    if nodes == [] do
      {:ok,
       %Result{
         layout: :layered,
         width: config.padding * 2.0,
         height: config.padding * 2.0,
         nodes: [],
         edges: [],
         clusters: [],
         meta: %{direction: config.direction, layer_count: 0, reversed_edges: 0, crossings: 0}
       }}
    else
      edges = Graph.edges(graph)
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

      cluster_lookup = Map.new(nodes, fn node -> {node.id, node.cluster || ""} end)
      non_loops = Enum.reject(edges, fn edge -> edge.source == edge.target end)

      reversed_ids = find_back_edges(nodes, non_loops)

      dag_edges =
        Enum.map(non_loops, fn edge ->
          if MapSet.member?(reversed_ids, edge.id) do
            {edge.id, edge.target, edge.source}
          else
            {edge.id, edge.source, edge.target}
          end
        end)

      layers = assign_layers(nodes, dag_edges)

      {layers, layout_sizes, layer_edges, edge_dummies, denied_long_edges} =
        insert_dummies(layers, layout_sizes, dag_edges, reversed_ids, config.max_dummy_nodes)

      {ordered_layers, crossings} =
        reduce_crossings(layers, layer_edges, cluster_lookup, config.crossing_sweeps)

      {coords, y_map} =
        assign_coordinates(
          ordered_layers,
          layer_edges,
          layout_sizes,
          config.node_sep,
          config.layer_sep
        )

      fallback_waypoints =
        build_fallback_waypoints(
          denied_long_edges,
          ordered_layers,
          layers,
          coords,
          y_map,
          layout_sizes,
          reversed_ids,
          config.node_sep,
          config.layer_sep
        )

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
        dummy_waypoints =
          Map.new(edge_dummies, fn {edge_id, dummy_ids} ->
            pts = Enum.map(dummy_ids, fn dummy_id -> Map.fetch!(transformed, dummy_id) end)
            {edge_id, pts}
          end)

        transformed_fallback =
          Map.new(fallback_waypoints, fn {edge_id, pts} ->
            {edge_id, Enum.map(pts, &transform_point(&1, config.direction))}
          end)

        node_map = Map.new(positioned_nodes, fn node -> {node.id, node} end)

        routed_edges =
          Routing.route_edges(
            edges,
            node_map,
            style: config.edge_routing,
            direction: config.direction,
            waypoints: dummy_waypoints,
            side_channels: transformed_fallback,
            reversed_ids: reversed_ids
          )

        raw_result = %Result{
          layout: :layered,
          width: 0.0,
          height: 0.0,
          nodes: positioned_nodes,
          edges: routed_edges,
          clusters: clusters,
          meta: %{
            direction: config.direction,
            layer_count: map_size(ordered_layers),
            reversed_edges: MapSet.size(reversed_ids),
            crossings: crossings
          }
        }

        normalize_result_bounds(raw_result, config.padding)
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

  # Iterative 3-color DFS finds back-edges deterministically without deep stack usage.
  defp find_back_edges(nodes, edges) do
    out_adj =
      Enum.reduce(edges, %{}, fn edge, acc ->
        Map.update(acc, edge.source, [edge], fn list -> [edge | list] end)
      end)
      |> Map.new(fn {u, list} ->
        {u, Enum.sort_by(list, fn e -> {e.target, e.id} end)}
      end)

    in_deg =
      Enum.reduce(edges, %{}, fn edge, acc ->
        Map.update(acc, edge.target, 1, &(&1 + 1))
      end)

    order =
      nodes
      |> Enum.map(fn node -> node.id end)
      |> Enum.sort_by(fn id ->
        {Map.get(in_deg, id, 0), -length(Map.get(out_adj, id, [])), id}
      end)

    {_state, reversed} =
      Enum.reduce(order, {%{}, MapSet.new()}, fn root, {state, rev} ->
        if Map.has_key?(state, root) do
          {state, rev}
        else
          dfs_loop([{:enter, root}], out_adj, state, rev)
        end
      end)

    reversed
  end

  defp dfs_loop([], _out_adj, state, rev), do: {state, rev}

  defp dfs_loop([{:exit, u} | stack], out_adj, state, rev) do
    dfs_loop(stack, out_adj, Map.put(state, u, :done), rev)
  end

  defp dfs_loop([{:enter, u} | stack], out_adj, state, rev) do
    case Map.get(state, u) do
      nil ->
        next_state = Map.put(state, u, :visiting)
        edges = Map.get(out_adj, u, [])
        dfs_loop([{:edges, u, edges}, {:exit, u} | stack], out_adj, next_state, rev)

      _visited ->
        dfs_loop(stack, out_adj, state, rev)
    end
  end

  defp dfs_loop([{:edges, _u, []} | stack], out_adj, state, rev) do
    dfs_loop(stack, out_adj, state, rev)
  end

  defp dfs_loop([{:edges, u, [edge | rest]} | stack], out_adj, state, rev) do
    v = edge.target

    case Map.get(state, v) do
      :visiting ->
        dfs_loop([{:edges, u, rest} | stack], out_adj, state, MapSet.put(rev, edge.id))

      :done ->
        dfs_loop([{:edges, u, rest} | stack], out_adj, state, rev)

      nil ->
        dfs_loop([{:enter, v}, {:edges, u, rest} | stack], out_adj, state, rev)
    end
  end

  defp assign_layers(nodes, dag_edges) do
    node_ids = Enum.map(nodes, fn node -> node.id end)

    unique_pairs =
      dag_edges
      |> Enum.map(fn {_id, u, v} -> {u, v} end)
      |> Enum.uniq()
      |> Enum.sort()

    {out_map, in_deg} =
      Enum.reduce(unique_pairs, {%{}, Map.new(node_ids, &{&1, 0})}, fn {u, v}, {out_m, deg} ->
        next_out = Map.update(out_m, u, [v], fn list -> [v | list] end)
        next_deg = Map.update!(deg, v, &(&1 + 1))
        {next_out, next_deg}
      end)

    out_map = Map.new(out_map, fn {u, vs} -> {u, Enum.reverse(vs)} end)

    initial_queue =
      node_ids
      |> Enum.filter(fn id -> Map.fetch!(in_deg, id) == 0 end)
      |> :queue.from_list()

    initial_layers = Map.new(node_ids, &{&1, 0})

    {topo_rev, layers} = kahn_loop(initial_queue, out_map, in_deg, initial_layers, [])

    # Pull source-side nodes closer to their children to shorten edge spans.
    Enum.reduce(topo_rev, layers, fn u, acc ->
      case Map.get(out_map, u, []) do
        [] ->
          acc

        children ->
          min_child = children |> Enum.map(&Map.fetch!(acc, &1)) |> Enum.min()
          current = Map.fetch!(acc, u)
          if min_child - 1 > current, do: Map.put(acc, u, min_child - 1), else: acc
      end
    end)
  end

  defp kahn_loop(queue, out_map, in_deg, layers, topo_rev) do
    case :queue.out(queue) do
      {:empty, _} ->
        {topo_rev, layers}

      {{:value, u}, rest_queue} ->
        u_layer = Map.fetch!(layers, u)
        children = Map.get(out_map, u, [])

        {next_q, next_deg, next_layers} =
          Enum.reduce(children, {rest_queue, in_deg, layers}, fn v, {q, deg, lmap} ->
            new_l = max(Map.fetch!(lmap, v), u_layer + 1)
            new_d = Map.fetch!(deg, v) - 1
            q2 = if new_d == 0, do: :queue.in(v, q), else: q
            {q2, Map.put(deg, v, new_d), Map.put(lmap, v, new_l)}
          end)

        kahn_loop(next_q, out_map, next_deg, next_layers, [u | topo_rev])
    end
  end

  defp insert_dummies(layers, sizes, dag_edges, reversed_ids, max_dummies) do
    sorted_dag_edges = Enum.sort_by(dag_edges, fn {edge_id, _u, _v} -> edge_id end)
    init = {layers, sizes, [], %{}, [], 0}

    {layers2, sizes2, layer_edges, edge_dummies, denied_rev, _count} =
      Enum.reduce(sorted_dag_edges, init, fn {edge_id, u, v}, {lmap, smap, le, ed, den, cnt} ->
        lu = Map.fetch!(lmap, u)
        lv = Map.fetch!(lmap, v)
        span = lv - lu

        cond do
          span <= 1 ->
            {lmap, smap, [{u, v} | le], ed, den, cnt}

          cnt + (span - 1) <= max_dummies ->
            dummy_ids =
              for step <- 1..(span - 1)//1 do
                {:dummy, edge_id, step}
              end

            lmap2 =
              dummy_ids
              |> Enum.with_index(1)
              |> Enum.reduce(lmap, fn {did, step}, acc -> Map.put(acc, did, lu + step) end)

            smap2 =
              Enum.reduce(dummy_ids, smap, fn did, acc ->
                Map.put(acc, did, {@dummy_width, 0.0})
              end)

            chain = [u | dummy_ids] ++ [v]

            seg_edges =
              chain
              |> Enum.chunk_every(2, 1, :discard)
              |> Enum.map(fn [a, b] -> {a, b} end)

            ordered_dummies =
              if MapSet.member?(reversed_ids, edge_id) do
                Enum.reverse(dummy_ids)
              else
                dummy_ids
              end

            next_ed = Map.put(ed, edge_id, ordered_dummies)
            {lmap2, smap2, seg_edges ++ le, next_ed, den, cnt + span - 1}

          true ->
            {lmap, smap, [{u, v} | le], ed, [{edge_id, u, v} | den], cnt}
        end
      end)

    {layers2, sizes2, layer_edges, edge_dummies, Enum.reverse(denied_rev)}
  end

  defp reduce_crossings(layers, layer_edges, cluster_lookup, sweeps) do
    max_layer = layers |> Map.values() |> Enum.max(fn -> 0 end)

    grouped =
      layers
      |> Enum.group_by(fn {_id, l} -> l end, fn {id, _l} -> id end)
      |> Map.new(fn {l, ids} ->
        sorted = Enum.sort_by(ids, fn id -> {cluster_key(id, cluster_lookup), sort_key(id)} end)
        {l, sorted}
      end)

    if max_layer == 0 do
      {grouped, 0}
    else
      {up_adj, down_adj} =
        Enum.reduce(layer_edges, {%{}, %{}}, fn {u, v}, {up, down} ->
          lu = Map.fetch!(layers, u)
          lv = Map.fetch!(layers, v)

          if lv == lu + 1 do
            {
              Map.update(up, v, [u], fn list -> [u | list] end),
              Map.update(down, u, [v], fn list -> [v | list] end)
            }
          else
            {up, down}
          end
        end)

      initial_score = total_crossings(grouped, down_adj, max_layer)

      if sweeps == 0 or initial_score == 0 do
        {grouped, initial_score}
      else
        sweep_init = {grouped, grouped, initial_score}

        {_cur, best, best_score} =
          Enum.reduce(1..sweeps//1, sweep_init, fn _s, {cur, b, b_score} ->
            after_down =
              Enum.reduce(1..max_layer//1, cur, fn l, acc ->
                prev_pos = position_index(Map.get(acc, l - 1, []))
                order_layer(acc, l, up_adj, prev_pos, cluster_lookup)
              end)

            down_score = total_crossings(after_down, down_adj, max_layer)
            {b1, bs1} = pick_better(after_down, down_score, b, b_score)

            after_up =
              Enum.reduce((max_layer - 1)..0//-1, after_down, fn l, acc ->
                next_pos = position_index(Map.get(acc, l + 1, []))
                order_layer(acc, l, down_adj, next_pos, cluster_lookup)
              end)

            up_score = total_crossings(after_up, down_adj, max_layer)
            {b2, bs2} = pick_better(after_up, up_score, b1, bs1)
            {after_up, b2, bs2}
          end)

        {best, best_score}
      end
    end
  end

  defp pick_better(cand, cand_score, _best, best_score) when cand_score < best_score do
    {cand, cand_score}
  end

  defp pick_better(_cand, _cand_score, best, best_score), do: {best, best_score}

  defp total_crossings(layers_map, down_adj, max_layer) do
    Enum.reduce(0..(max_layer - 1)//1, 0, fn l, acc ->
      upper = Map.get(layers_map, l, [])
      lower = Map.get(layers_map, l + 1, [])
      acc + count_adjacent_crossings(upper, lower, down_adj)
    end)
  end

  # Counts crossings between two adjacent layers in O(E log E) via merge-sort inversions.
  defp count_adjacent_crossings([], _lower, _down_adj), do: 0
  defp count_adjacent_crossings(_upper, [], _down_adj), do: 0

  defp count_adjacent_crossings(upper, lower, down_adj) do
    lower_pos = position_index(lower)

    v_seq =
      upper
      |> Enum.flat_map(fn u ->
        down_adj
        |> Map.get(u, [])
        |> Enum.flat_map(fn v ->
          case Map.fetch(lower_pos, v) do
            {:ok, idx} -> [idx]
            :error -> []
          end
        end)
        |> Enum.sort()
      end)

    {_sorted, inversions} = count_inversions(v_seq)
    inversions
  end

  defp count_inversions([]), do: {[], 0}
  defp count_inversions([x]), do: {[x], 0}

  defp count_inversions(list) do
    mid = div(length(list), 2)
    {left, right} = Enum.split(list, mid)
    {sorted_l, inv_l} = count_inversions(left)
    {sorted_r, inv_r} = count_inversions(right)
    {merged, cross} = merge_count(sorted_l, sorted_r, length(sorted_l), [], 0)
    {merged, inv_l + inv_r + cross}
  end

  defp merge_count([], right, _len_l, acc, inv), do: {Enum.reverse(acc, right), inv}
  defp merge_count(left, [], _len_l, acc, inv), do: {Enum.reverse(acc, left), inv}

  defp merge_count([l | lt] = left, [r | rt] = right, len_l, acc, inv) do
    if l <= r do
      merge_count(lt, right, len_l - 1, [l | acc], inv)
    else
      merge_count(left, rt, len_l, [r | acc], inv + len_l)
    end
  end

  defp order_layer(layers_map, layer_idx, neighbor_map, ref_pos, cluster_lookup) do
    nodes = Map.get(layers_map, layer_idx, [])
    current_pos = position_index(nodes)

    sorted =
      Enum.sort_by(nodes, fn id ->
        nbs = Map.get(neighbor_map, id, [])
        bary = barycenter(nbs, ref_pos, Map.fetch!(current_pos, id))
        {Float.round(bary, 4), cluster_key(id, cluster_lookup), sort_key(id)}
      end)

    Map.put(layers_map, layer_idx, sorted)
  end

  defp barycenter([], _ref_pos, fallback), do: fallback * 1.0

  defp barycenter(neighbors, ref_pos, fallback) do
    {sum, count} =
      Enum.reduce(neighbors, {0.0, 0}, fn nb, {s, c} ->
        case Map.fetch(ref_pos, nb) do
          {:ok, pos} -> {s + pos, c + 1}
          :error -> {s, c}
        end
      end)

    if count == 0, do: fallback * 1.0, else: sum / count
  end

  defp position_index(ids) do
    ids
    |> Enum.with_index()
    |> Map.new()
  end

  defp cluster_key(id, cluster_lookup) when is_binary(id), do: Map.get(cluster_lookup, id, "")
  defp cluster_key({:dummy, _edge_id, _step}, _cluster_lookup), do: ""

  defp sort_key(id) when is_binary(id), do: {0, id, 0}
  defp sort_key({:dummy, edge_id, step}), do: {1, edge_id, step}

  defp assign_coordinates(ordered_layers, layer_edges, layout_sizes, node_sep, layer_sep) do
    layer_indices = ordered_layers |> Map.keys() |> Enum.sort()

    {y_map, _cursor} =
      Enum.reduce(layer_indices, {%{}, 0.0}, fn l, {ymap, y_cursor} ->
        ids = Map.fetch!(ordered_layers, l)

        row_h =
          ids
          |> Enum.map(fn id -> elem(Map.fetch!(layout_sizes, id), 1) end)
          |> Enum.max(fn -> 32.0 end)
          |> max(16.0)

        cy = y_cursor + row_h / 2.0
        {Map.put(ymap, l, cy), y_cursor + row_h + layer_sep}
      end)

    initial_x =
      Enum.reduce(layer_indices, %{}, fn l, xmap ->
        ids = Map.fetch!(ordered_layers, l)
        place_row_centered(ids, layout_sizes, node_sep, xmap)
      end)

    {up_adj, down_adj} = build_neighbor_maps(layer_edges)
    rev_indices = Enum.reverse(layer_indices)

    aligned_x =
      initial_x
      |> align_sweep(layer_indices, ordered_layers, up_adj, layout_sizes, node_sep)
      |> align_sweep(rev_indices, ordered_layers, down_adj, layout_sizes, node_sep)

    coords =
      Enum.reduce(layer_indices, %{}, fn l, acc ->
        cy = Map.fetch!(y_map, l)

        Enum.reduce(Map.fetch!(ordered_layers, l), acc, fn id, inner ->
          Map.put(inner, id, {Map.fetch!(aligned_x, id), cy})
        end)
      end)

    {coords, y_map}
  end

  # Routes edges denied dummy nodes through a vertical side channel to the right
  # of every layer. Each denied edge gets exactly two waypoints (channel entry and
  # exit), so fallback work and output stay O(1) per edge however many layers it
  # spans. Channel offsets are capped so many denied edges cannot widen the canvas
  # without bound; capped channels share the outermost lane.
  @max_fallback_lanes 32
  @fallback_lane_step 14.0

  defp build_fallback_waypoints([], _ord, _layers, _coords, _y_map, _sizes, _rev, _sep, _gap),
    do: %{}

  defp build_fallback_waypoints(
         denied,
         ordered_layers,
         layers,
         coords,
         y_map,
         sizes,
         rev,
         sep,
         gap
       ) do
    {max_right, row_half_heights} =
      Enum.reduce(ordered_layers, {0.0, %{}}, fn {layer, ids}, {right, heights} ->
        {row_right, half_height} =
          Enum.reduce(ids, {right, 0.0}, fn id, {right_edge, half_height} ->
            {cx, _cy} = Map.fetch!(coords, id)
            {w, h} = Map.fetch!(sizes, id)
            {max(right_edge, cx + w / 2.0), max(half_height, h / 2.0)}
          end)

        {row_right, Map.put(heights, layer, half_height)}
      end)

    denied
    |> Enum.with_index(1)
    |> Map.new(fn {{edge_id, u, v}, idx} ->
      lu = Map.fetch!(layers, u)
      lv = Map.fetch!(layers, v)
      channel_x = max_right + sep + min(idx, @max_fallback_lanes) * @fallback_lane_step

      entry_y = Map.fetch!(y_map, lu) + Map.fetch!(row_half_heights, lu) + gap / 2.0
      exit_y = Map.fetch!(y_map, lv) - Map.fetch!(row_half_heights, lv) - gap / 2.0
      pts = [{channel_x, entry_y}, {channel_x, exit_y}]
      ordered_pts = if MapSet.member?(rev, edge_id), do: Enum.reverse(pts), else: pts
      {edge_id, ordered_pts}
    end)
  end

  defp place_row_centered([], _sizes, _sep, xmap), do: xmap

  defp place_row_centered(ids, sizes, sep, xmap) do
    {placed_rev, total_w} =
      Enum.reduce(ids, {[], 0.0}, fn id, {acc, cursor} ->
        {w, _h} = Map.fetch!(sizes, id)
        start = if acc == [], do: cursor, else: cursor + sep
        cx = start + w / 2.0
        {[{id, cx} | acc], start + w}
      end)

    offset = total_w / 2.0

    Enum.reduce(placed_rev, xmap, fn {id, cx}, acc ->
      Map.put(acc, id, cx - offset)
    end)
  end

  defp build_neighbor_maps(layer_edges) do
    Enum.reduce(layer_edges, {%{}, %{}}, fn {u, v}, {up, down} ->
      {
        Map.update(up, v, [u], fn list -> [u | list] end),
        Map.update(down, u, [v], fn list -> [v | list] end)
      }
    end)
  end

  defp align_sweep(xmap, layer_indices, ordered_layers, adj, sizes, sep) do
    Enum.reduce(layer_indices, xmap, fn l, acc ->
      ids = Map.fetch!(ordered_layers, l)
      align_row(ids, acc, adj, sizes, sep)
    end)
  end

  defp align_row([], xmap, _adj, _sizes, _sep), do: xmap

  defp align_row(ids, xmap, adj, sizes, sep) do
    desired =
      Enum.map(ids, fn id ->
        curr = Map.fetch!(xmap, id)

        target =
          case Map.get(adj, id, []) do
            [] ->
              curr

            nbs ->
              sum = Enum.reduce(nbs, 0.0, fn nb, s -> s + Map.fetch!(xmap, nb) end)
              sum / length(nbs)
          end

        {id, target}
      end)

    # Clamp left-to-right to preserve ordering and prevent any horizontal overlap.
    {clamped_rev, _prev} =
      Enum.reduce(desired, {[], nil}, fn {id, target}, {acc, prev} ->
        {w, _h} = Map.fetch!(sizes, id)

        pos =
          case prev do
            nil ->
              target

            {prev_x, prev_w} ->
              max(target, prev_x + prev_w / 2.0 + sep + w / 2.0)
          end

        {[{id, pos} | acc], {pos, w}}
      end)

    clamped = Enum.reverse(clamped_rev)

    shift =
      Enum.zip(clamped, desired)
      |> Enum.reduce(0.0, fn {{_id, cx}, {_id2, dx}}, s -> s + (cx - dx) end)
      |> Kernel./(length(clamped))

    Enum.reduce(clamped, xmap, fn {id, cx}, acc ->
      Map.put(acc, id, cx - shift)
    end)
  end

  defp transform_coords(coords, direction) do
    Map.new(coords, fn {id, pt} -> {id, transform_point(pt, direction)} end)
  end

  defp transform_point({x, y}, :top_to_bottom), do: {x, y}
  defp transform_point({x, y}, :bottom_to_top), do: {x, -y}
  defp transform_point({x, y}, :left_to_right), do: {y, x}
  defp transform_point({x, y}, :right_to_left), do: {-y, x}

  defp parse_opts(opts, budget) do
    with {:ok, direction} <-
           validate_enum(:direction, Keyword.get(opts, :direction, :top_to_bottom), @directions),
         {:ok, layer_sep} <- validate_pos_num(:layer_sep, Keyword.get(opts, :layer_sep, 64.0)),
         {:ok, node_sep} <- validate_pos_num(:node_sep, Keyword.get(opts, :node_sep, 28.0)),
         {:ok, padding} <- validate_non_neg_num(:padding, Keyword.get(opts, :padding, 24.0)),
         {:ok, cluster_padding} <-
           validate_non_neg_num(:cluster_padding, Keyword.get(opts, :cluster_padding, 16.0)),
         {:ok, cluster_header} <-
           validate_non_neg_num(:cluster_header, Keyword.get(opts, :cluster_header, 22.0)),
         {:ok, crossing_sweeps} <-
           validate_non_neg_int(:crossing_sweeps, Keyword.get(opts, :crossing_sweeps, 4)),
         :ok <-
           Budget.check_limit(:max_crossing_sweeps, crossing_sweeps, budget.max_crossing_sweeps),
         {:ok, edge_routing} <-
           validate_enum(
             :edge_routing,
             Keyword.get(opts, :edge_routing, :bezier),
             @routing_styles
           ) do
      {:ok,
       %{
         direction: direction,
         layer_sep: layer_sep,
         node_sep: node_sep,
         padding: padding,
         cluster_padding: cluster_padding,
         cluster_header: cluster_header,
         crossing_sweeps: crossing_sweeps,
         edge_routing: edge_routing,
         max_dummy_nodes: budget.max_dummy_nodes
       }}
    end
  end

  defp validate_enum(key, value, allowed) do
    if value in allowed, do: {:ok, value}, else: {:error, {:invalid_option, key, value}}
  end

  defp validate_pos_num(key, val) do
    Budget.positive_float(val, @max_spacing, {:invalid_option, key, val})
  end

  defp validate_non_neg_num(key, val) do
    Budget.bounded_float(val, 0, @max_spacing, {:invalid_option, key, val})
  end

  defp validate_non_neg_int(_key, val) when is_integer(val) and val >= 0, do: {:ok, val}
  defp validate_non_neg_int(key, val), do: {:error, {:invalid_option, key, val}}
end
