defmodule AB.Graph.Layout.Force do
  @moduledoc """
  Deterministic Fruchterman-Reingold force-directed layout for general graphs.

  Seeds nodes deterministically on cluster-grouped golden-angle spirals, uses
  exact O(N^2) repulsion for small graphs (N <= 80), and switches to a top-down
  Barnes-Hut quadtree with containment checks and bounded oversized-leaf work
  for larger graphs. Coincident seeds separate deterministically and final canvas
  bounds include routed edge extents.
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

  @golden_angle 2.399963229728653
  @exact_threshold 80
  @quadtree_bucket 8
  @quadtree_max_depth 12
  @oversized_leaf_cap 32
  @max_spring_weight 4.0
  @routing_styles [:straight, :bezier]

  @doc "Runs the force-directed layout with default options."
  @spec layout(Graph.t()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph), do: layout(graph, [])

  @doc """
  Computes a deterministic force-directed layout for `graph`.

  Options:

    * `:width` - target reference canvas width (default `960.0`)
    * `:height` - target reference canvas height (default `640.0`)
    * `:iterations` - `:auto` (default) or a positive integer up to `budget.max_iterations`
    * `:theta` - Barnes-Hut approximation ratio (default `0.9`)
    * `:ideal_length` - `:auto` (default) or a positive number
    * `:gravity` - central pull preventing drift (default `0.08`)
    * `:cluster_gravity` - pull toward cluster centroids (default `0.15`)
    * `:padding` - outer diagram margin (default `24.0`)
    * `:cluster_padding` - inner padding for cluster boxes (default `16.0`)
    * `:cluster_header` - top label band for cluster boxes (default `22.0`)
    * `:edge_routing` - `:straight` (default) or `:bezier`
    * `:initial_positions` - optional `%{node_id => {x, y}}` bounded warm-start map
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

  @doc """
  Computes repulsion forces for `pos_list` using `:exact` or `:barnes_hut`.

  Exposed for verification and property testing against exact pairwise forces.
  Returns `{:error, {:invalid_argument, :repulsion_forces, args}}` for malformed input.
  """
  @spec repulsion_forces([{String.t(), float(), float()}], float(), :exact | :barnes_hut, float()) ::
          %{String.t() => {float(), float()}} | {:error, term()}
  def repulsion_forces(pos_list, k_sq, method, theta) do
    valid? =
      valid_positions?(pos_list) and is_float(k_sq) and k_sq > 0.0 and k_sq <= 1.0e15 and
        is_float(theta) and theta > 0.0 and theta <= 100.0 and method in [:exact, :barnes_hut]

    if valid? do
      do_repulsion(pos_list, k_sq, method, theta)
    else
      {:error, {:invalid_argument, :repulsion_forces, {pos_list, k_sq, method, theta}}}
    end
  end

  defp valid_positions?(list) when is_list(list) do
    Enum.all?(list, fn
      {id, x, y} ->
        is_binary(id) and is_float(x) and is_float(y) and abs(x) <= 1.0e12 and abs(y) <= 1.0e12

      _other ->
        false
    end)
  end

  defp valid_positions?(_other), do: false

  defp do_repulsion([], _k_sq, _method, _theta), do: %{}
  defp do_repulsion(pos_list, k_sq, :exact, _theta), do: exact_repulsion(pos_list, k_sq)

  defp do_repulsion(pos_list, k_sq, :barnes_hut, theta) do
    barnes_hut_repulsion(pos_list, k_sq, theta)
  end

  defp do_layout(graph, config) do
    nodes = Graph.nodes(graph)

    if nodes == [] do
      {:ok,
       %Result{
         layout: :force,
         width: config.padding * 2.0,
         height: config.padding * 2.0,
         nodes: [],
         edges: [],
         clusters: [],
         meta: %{iterations: 0, method: :exact}
       }}
    else
      edges = Graph.edges(graph)
      node_count = length(nodes)

      sizes =
        Map.new(nodes, fn node ->
          {node.id, Label.measure_node(node)}
        end)

      k = compute_ideal_length(config, sizes, node_count)
      iterations = resolve_iterations(config.iterations, node_count, config.max_iterations)
      method = if node_count <= @exact_threshold, do: :exact, else: :barnes_hut

      pos_list = initial_positions(nodes, k, config.initial_positions)
      spring_edges = dedupe_spring_edges(edges)
      cluster_of = Map.new(nodes, fn node -> {node.id, node.cluster} end)
      has_clusters? = Enum.any?(nodes, fn node -> node.cluster != nil end)
      max_step = max(k * 2.5, max(config.width, config.height) * 0.12)

      final_pos_list =
        if node_count == 1 do
          pos_list
        else
          simulate(
            pos_list,
            spring_edges,
            cluster_of,
            has_clusters?,
            k,
            iterations,
            max_step,
            method,
            config
          )
        end

      pos_map = Map.new(final_pos_list, fn {id, x, y} -> {id, {x, y}} end)

      positioned_nodes =
        Enum.map(nodes, fn node ->
          {cx, cy} = Map.fetch!(pos_map, node.id)
          {w, h} = Map.fetch!(sizes, node.id)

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
        routed_edges = Routing.route_edges(edges, node_map, style: config.edge_routing)

        raw_result = %Result{
          layout: :force,
          width: 0.0,
          height: 0.0,
          nodes: positioned_nodes,
          edges: routed_edges,
          clusters: clusters,
          meta: %{iterations: iterations, method: method, ideal_length: Float.round(k, 2)}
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

  defp compute_ideal_length(%{ideal_length: val}, _sizes, _n) when is_float(val), do: val

  defp compute_ideal_length(%{width: width, height: height}, sizes, n) do
    avg_dim =
      sizes
      |> Map.values()
      |> Enum.reduce(0.0, fn {w, h}, acc -> acc + max(w, h) end)
      |> Kernel./(max(n, 1))

    area_k = :math.sqrt(width * height / max(n, 1)) * 0.75
    max(avg_dim * 1.35, area_k)
  end

  # Explicit counts were already checked against the budget; :auto is capped by it.
  defp resolve_iterations(n, _count, _limit) when is_integer(n), do: n
  defp resolve_iterations(:auto, count, limit), do: min(auto_iterations(count), limit)

  defp auto_iterations(count) when count <= 100, do: 80
  defp auto_iterations(count) when count <= 400, do: 50
  defp auto_iterations(count) when count <= 1_200, do: 30
  defp auto_iterations(_count), do: 20

  defp initial_positions(nodes, k, seed_map) do
    cluster_ids =
      nodes
      |> Enum.map(& &1.cluster)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    cluster_centers = build_cluster_centers(cluster_ids, length(nodes), k)

    nodes
    |> Enum.group_by(fn node -> node.cluster end)
    |> Enum.sort_by(fn {cid, _list} -> cid || "" end)
    |> Enum.flat_map(fn {cid, group} ->
      {ox, oy} = Map.get(cluster_centers, cid, {0.0, 0.0})

      group
      |> Enum.sort_by(& &1.id)
      |> Enum.with_index()
      |> Enum.map(fn {node, idx} ->
        case Map.get(seed_map, node.id) do
          {sx, sy} ->
            {node.id, sx, sy}

          nil ->
            radius = k * 0.65 * :math.sqrt((idx + 1) * 1.0)
            angle = idx * @golden_angle
            {node.id, ox + radius * :math.cos(angle), oy + radius * :math.sin(angle)}
        end
      end)
    end)
  end

  defp build_cluster_centers(cluster_ids, _node_count, _k) when length(cluster_ids) <= 1 do
    %{}
  end

  defp build_cluster_centers(cluster_ids, node_count, k) do
    count = length(cluster_ids)
    ring_radius = k * :math.sqrt(max(node_count, 1) * 1.0) * 0.65

    cluster_ids
    |> Enum.with_index()
    |> Map.new(fn {cid, idx} ->
      angle = 2.0 * :math.pi() * idx / count
      {cid, {ring_radius * :math.cos(angle), ring_radius * :math.sin(angle)}}
    end)
  end

  # Cap single and merged edge weights consistently so parallel edges never weaken a spring.
  defp dedupe_spring_edges(edges) do
    edges
    |> Enum.reject(fn edge -> edge.source == edge.target end)
    |> Enum.reduce(%{}, fn edge, acc ->
      pair =
        if edge.source <= edge.target do
          {edge.source, edge.target}
        else
          {edge.target, edge.source}
        end

      capped = min(edge.weight, @max_spring_weight)
      Map.update(acc, pair, capped, fn w -> min(w + capped, @max_spring_weight) end)
    end)
    |> Enum.sort_by(fn {pair, _w} -> pair end)
    |> Enum.map(fn {{u, v}, w} -> {u, v, w} end)
  end

  defp simulate(
         pos_list,
         spring_edges,
         cluster_of,
         has_clusters?,
         k,
         iterations,
         max_step,
         method,
         config
       ) do
    k_sq = k * k
    max_coord = Budget.max_coordinate()

    Enum.reduce(0..(iterations - 1)//1, pos_list, fn iter, cur_pos ->
      temp = max(max_step * (1.0 - iter / iterations), 0.5)
      pos_map = Map.new(cur_pos, fn {id, x, y} -> {id, {x, y}} end)

      rep_forces = do_repulsion(cur_pos, k_sq, method, config.theta)
      with_attr = apply_attraction(rep_forces, spring_edges, pos_map, k)

      cluster_centroids =
        if has_clusters? and config.cluster_gravity > 0.0 do
          compute_cluster_centroids(cur_pos, cluster_of)
        else
          %{}
        end

      Enum.map(cur_pos, fn {id, x, y} ->
        {fx0, fy0} = Map.fetch!(with_attr, id)

        fx1 = fx0 - x * config.gravity * k * 0.25
        fy1 = fy0 - y * config.gravity * k * 0.25

        {fx, fy} =
          case Map.get(cluster_centroids, Map.get(cluster_of, id)) do
            {ccx, ccy} ->
              {fx1 + (ccx - x) * config.cluster_gravity * k * 0.1,
               fy1 + (ccy - y) * config.cluster_gravity * k * 0.1}

            nil ->
              {fx1, fy1}
          end

        disp = :math.sqrt(max(fx * fx + fy * fy, 0.0))

        if disp > 1.0e-6 do
          step = min(disp, temp)
          nx = clamp_coord(x + fx / disp * step, max_coord)
          ny = clamp_coord(y + fy / disp * step, max_coord)
          {id, nx, ny}
        else
          {id, x, y}
        end
      end)
    end)
  end

  defp clamp_coord(val, limit) do
    val |> max(-limit) |> min(limit)
  end

  defp exact_repulsion(pos_list, k_sq) do
    Map.new(pos_list, fn {id, x, y} ->
      {fx, fy} =
        Enum.reduce(pos_list, {0.0, 0.0}, fn {oid, ox, oy}, {ax, ay} ->
          if oid == id do
            {ax, ay}
          else
            {dfx, dfy} = pair_repulsion(id, x, y, oid, ox, oy, k_sq)
            {ax + dfx, ay + dfy}
          end
        end)

      {id, {fx, fy}}
    end)
  end

  # Deterministic equal-and-opposite repulsion separates coincident seeds cleanly.
  defp pair_repulsion(id, x, y, oid, ox, oy, k_sq) do
    dx = x - ox
    dy = y - oy
    raw_sq = dx * dx + dy * dy

    if raw_sq < 1.0e-6 do
      {ux, uy} = deterministic_unit_vector(id, oid)
      {ux * k_sq, uy * k_sq}
    else
      inv = k_sq / (raw_sq + 0.01)
      {dx * inv, dy * inv}
    end
  end

  defp deterministic_unit_vector(id, oid) do
    {a, b, sign} = if id < oid, do: {id, oid, 1.0}, else: {oid, id, -1.0}
    hash = :erlang.phash2({a, b}, 360)
    angle = hash * (:math.pi() / 180.0)
    {sign * :math.cos(angle), sign * :math.sin(angle)}
  end

  defp barnes_hut_repulsion(pos_list, k_sq, theta) do
    tree = build_quadtree(pos_list)
    theta_sq = theta * theta

    Map.new(pos_list, fn {id, x, y} ->
      force = query_quadtree(tree, id, x, y, k_sq, theta_sq, true, {0.0, 0.0})
      {id, force}
    end)
  end

  defp build_quadtree(pos_list) do
    [{_id, x0, y0} | rest] = pos_list

    {min_x, min_y, max_x, max_y} =
      Enum.reduce(rest, {x0, y0, x0, y0}, fn {_id, x, y}, {lx, ly, hx, hy} ->
        {min(lx, x), min(ly, y), max(hx, x), max(hy, y)}
      end)

    size = max(max_x - min_x, max_y - min_y) + 1.0
    build_qt_node(pos_list, min_x, min_y, size, 0)
  end

  defp build_qt_node([], _ox, _oy, _size, _depth), do: :empty

  defp build_qt_node(pts, ox, oy, size, depth) do
    {count, sx, sy} =
      Enum.reduce(pts, {0, 0.0, 0.0}, fn {_id, x, y}, {c, ax, ay} ->
        {c + 1, ax + x, ay + y}
      end)

    mass = count * 1.0
    cx = sx / mass
    cy = sy / mass

    if count <= @quadtree_bucket or depth >= @quadtree_max_depth or size < 1.0e-3 do
      {:leaf, count, mass, cx, cy, pts}
    else
      half = size / 2.0
      mid_x = ox + half
      mid_y = oy + half

      {nw, ne, sw, se} =
        Enum.reduce(pts, {[], [], [], []}, fn {_id, x, y} = pt, {q1, q2, q3, q4} ->
          case quadrant(x, y, mid_x, mid_y) do
            0 -> {[pt | q1], q2, q3, q4}
            1 -> {q1, [pt | q2], q3, q4}
            2 -> {q1, q2, [pt | q3], q4}
            3 -> {q1, q2, q3, [pt | q4]}
          end
        end)

      next_d = depth + 1

      {
        :branch,
        mass,
        cx,
        cy,
        ox,
        oy,
        size,
        build_qt_node(nw, ox, oy, half, next_d),
        build_qt_node(ne, mid_x, oy, half, next_d),
        build_qt_node(sw, ox, mid_y, half, next_d),
        build_qt_node(se, mid_x, mid_y, half, next_d)
      }
    end
  end

  defp quadrant(x, y, mid_x, mid_y) do
    east = if x < mid_x, do: 0, else: 1
    south = if y < mid_y, do: 0, else: 2
    east + south
  end

  defp query_quadtree(:empty, _id, _x, _y, _k_sq, _theta, _inside?, acc), do: acc

  # Bounds oversized depth-cap leaves to O(1) work so coincident inputs never go quadratic.
  defp query_quadtree(
         {:leaf, count, mass, cx, cy, _pts},
         id,
         x,
         y,
         k_sq,
         _theta,
         inside?,
         {ax, ay}
       )
       when count > @oversized_leaf_cap do
    if inside? do
      other_mass = mass - 1.0

      if other_mass <= 0.0 do
        {ax, ay}
      else
        ocx = (mass * cx - x) / other_mass
        ocy = (mass * cy - y) / other_mass
        dx = x - ocx
        dy = y - ocy
        raw_sq = dx * dx + dy * dy

        if raw_sq < 1.0e-6 do
          {ux, uy} = deterministic_unit_vector(id, "__leaf__")
          {ax + ux * k_sq, ay + uy * k_sq}
        else
          inv = k_sq * other_mass / (raw_sq + 0.01)
          {ax + dx * inv, ay + dy * inv}
        end
      end
    else
      dx = x - cx
      dy = y - cy
      dist_sq = dx * dx + dy * dy + 0.01
      inv = k_sq * mass / dist_sq
      {ax + dx * inv, ay + dy * inv}
    end
  end

  defp query_quadtree(
         {:leaf, _count, _mass, _cx, _cy, pts},
         id,
         x,
         y,
         k_sq,
         _theta,
         _inside?,
         acc
       ) do
    Enum.reduce(pts, acc, fn {oid, ox, oy}, {ax, ay} ->
      if oid == id do
        {ax, ay}
      else
        {dfx, dfy} = pair_repulsion(id, x, y, oid, ox, oy, k_sq)
        {ax + dfx, ay + dfy}
      end
    end)
  end

  defp query_quadtree(
         {:branch, mass, cx, cy, ox, oy, size, nw, ne, sw, se},
         id,
         x,
         y,
         k_sq,
         theta_sq,
         inside?,
         acc
       ) do
    dx = x - cx
    dy = y - cy
    dist_sq = dx * dx + dy * dy + 0.01

    # Never approximate a branch cell containing the target point itself.
    # Avoids :math.sqrt/1 by comparing size^2 < theta^2 * dist^2.
    if not inside? and size * size < theta_sq * dist_sq do
      {ax, ay} = acc
      inv = k_sq * mass / dist_sq
      {ax + dx * inv, ay + dy * inv}
    else
      half = size / 2.0
      member = if inside?, do: quadrant(x, y, ox + half, oy + half)

      acc = query_quadtree(nw, id, x, y, k_sq, theta_sq, member == 0, acc)
      acc = query_quadtree(ne, id, x, y, k_sq, theta_sq, member == 1, acc)
      acc = query_quadtree(sw, id, x, y, k_sq, theta_sq, member == 2, acc)
      query_quadtree(se, id, x, y, k_sq, theta_sq, member == 3, acc)
    end
  end

  defp apply_attraction(forces, spring_edges, pos_map, k) do
    Enum.reduce(spring_edges, forces, fn {u, v, weight}, acc ->
      {xu, yu} = Map.fetch!(pos_map, u)
      {xv, yv} = Map.fetch!(pos_map, v)
      dx = xv - xu
      dy = yv - yu
      dist = :math.sqrt(max(dx * dx + dy * dy, 0.0))

      if dist > 1.0e-6 do
        factor = dist / k * weight
        dfx = dx * factor
        dfy = dy * factor

        acc
        |> Map.update!(u, fn {fx, fy} -> {fx + dfx, fy + dfy} end)
        |> Map.update!(v, fn {fx, fy} -> {fx - dfx, fy - dfy} end)
      else
        acc
      end
    end)
  end

  defp compute_cluster_centroids(pos_list, cluster_of) do
    pos_list
    |> Enum.reduce(%{}, fn {id, x, y}, acc ->
      case Map.get(cluster_of, id) do
        nil ->
          acc

        cid ->
          Map.update(acc, cid, {1, x, y}, fn {c, sx, sy} -> {c + 1, sx + x, sy + y} end)
      end
    end)
    |> Map.new(fn {cid, {c, sx, sy}} -> {cid, {sx / c, sy / c}} end)
  end

  defp parse_opts(opts, budget) do
    max_c = Budget.max_coordinate()

    with {:ok, width} <- validate_pos_num(:width, Keyword.get(opts, :width, 960.0), max_c),
         {:ok, height} <- validate_pos_num(:height, Keyword.get(opts, :height, 640.0), max_c),
         {:ok, iterations} <-
           validate_iterations(Keyword.get(opts, :iterations, :auto), budget.max_iterations),
         {:ok, theta} <- validate_pos_num(:theta, Keyword.get(opts, :theta, 0.9), 10.0),
         {:ok, ideal_length} <-
           validate_ideal_length(Keyword.get(opts, :ideal_length, :auto), max_c),
         {:ok, gravity} <-
           validate_non_neg_num(:gravity, Keyword.get(opts, :gravity, 0.08), 100.0),
         {:ok, cluster_gravity} <-
           validate_non_neg_num(
             :cluster_gravity,
             Keyword.get(opts, :cluster_gravity, 0.15),
             100.0
           ),
         {:ok, padding} <-
           validate_non_neg_num(:padding, Keyword.get(opts, :padding, 24.0), 10_000.0),
         {:ok, cluster_padding} <-
           validate_non_neg_num(
             :cluster_padding,
             Keyword.get(opts, :cluster_padding, 16.0),
             10_000.0
           ),
         {:ok, cluster_header} <-
           validate_non_neg_num(
             :cluster_header,
             Keyword.get(opts, :cluster_header, 22.0),
             10_000.0
           ),
         {:ok, edge_routing} <-
           validate_enum(
             :edge_routing,
             Keyword.get(opts, :edge_routing, :straight),
             @routing_styles
           ),
         {:ok, initial_positions} <-
           validate_initial_positions(Keyword.get(opts, :initial_positions, %{}), max_c) do
      {:ok,
       %{
         width: width,
         height: height,
         iterations: iterations,
         max_iterations: budget.max_iterations,
         theta: theta,
         ideal_length: ideal_length,
         gravity: gravity,
         cluster_gravity: cluster_gravity,
         padding: padding,
         cluster_padding: cluster_padding,
         cluster_header: cluster_header,
         edge_routing: edge_routing,
         initial_positions: initial_positions
       }}
    end
  end

  defp validate_iterations(:auto, _limit), do: {:ok, :auto}

  defp validate_iterations(n, limit) when is_integer(n) and n > 0 do
    if n <= limit do
      {:ok, n}
    else
      {:error, {:budget_exceeded, :max_iterations, n, limit}}
    end
  end

  defp validate_iterations(other, _limit), do: {:error, {:invalid_option, :iterations, other}}

  defp validate_ideal_length(:auto, _max), do: {:ok, :auto}

  defp validate_ideal_length(n, max_val) do
    Budget.positive_float(n, max_val, {:invalid_option, :ideal_length, n})
  end

  defp validate_initial_positions(map, max_c) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn
      {id, {sx, sy}}, {:ok, acc} when is_binary(id) ->
        err = {:invalid_option, :initial_positions, {id, {sx, sy}}}

        with {:ok, fx} <- Budget.bounded_float(sx, -max_c, max_c, err),
             {:ok, fy} <- Budget.bounded_float(sy, -max_c, max_c, err) do
          {:cont, {:ok, Map.put(acc, id, {fx, fy})}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end

      bad_entry, {:ok, _acc} ->
        {:halt, {:error, {:invalid_option, :initial_positions, bad_entry}}}
    end)
  end

  defp validate_initial_positions(other, _max_c) do
    {:error, {:invalid_option, :initial_positions, other}}
  end

  defp validate_enum(key, value, allowed) do
    if value in allowed, do: {:ok, value}, else: {:error, {:invalid_option, key, value}}
  end

  defp validate_pos_num(key, val, max_val) do
    Budget.positive_float(val, max_val, {:invalid_option, key, val})
  end

  defp validate_non_neg_num(key, val, max_val) do
    Budget.bounded_float(val, 0, max_val, {:invalid_option, key, val})
  end
end
