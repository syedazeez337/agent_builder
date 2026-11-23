defmodule AB.Graph.Routing do
  @moduledoc """
  Deterministic edge routing and SVG path generation.

  Style semantics:

    * `:straight` - straight clipped segments; parallel edges separate with quadratic
      curves and multi-layer waypoints produce polylines
    * `:polyline` - clipped polylines through waypoints; parallel edges without
      waypoints separate with quadratic curves
    * `:bezier` - smooth cubic Bezier curves aligned to layout flow, or quadratic
      splines through intermediate waypoints
    * `:orthogonal` - strictly horizontal and vertical segments (including when
      waypoints or parallel edge offsets are present)

  Self-loops always route as stacked cubic Bezier loops to the right of the
  owning node. Call `edge_bounds/2` after routing so canvas bounds include
  protruding loops, marker clearance and edge labels.
  """

  alias AB.Graph.Edge
  alias AB.Graph.Geometry
  alias AB.Graph.Label
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.RoutedEdge

  @typedoc "Supported edge routing styles."
  @type style :: :straight | :polyline | :bezier | :orthogonal

  @typedoc "Layout flow direction used for orthogonal and curved tangents."
  @type direction :: :top_to_bottom | :bottom_to_top | :left_to_right | :right_to_left

  @parallel_spacing 18.0
  @self_loop_step 22.0
  @label_offset 10.0
  @marker_clearance 6.0

  @doc """
  Routes all `edges` against `node_map` and returns deterministically ordered
  `AB.Graph.Layout.RoutedEdge` structs.
  """
  @spec route_edges([Edge.t()], %{String.t() => PositionedNode.t()}, keyword()) ::
          [RoutedEdge.t()] | {:error, term()}
  def route_edges(edges, node_map, opts \\ []) do
    if route_input?(edges, node_map, opts) do
      do_route_edges(edges, node_map, opts)
    else
      {:error, {:invalid_argument, :route_edges, {edges, node_map, opts}}}
    end
  end

  @styles [:straight, :polyline, :bezier, :orthogonal]
  @directions [:top_to_bottom, :bottom_to_top, :left_to_right, :right_to_left]

  defp route_input?(edges, node_map, opts) do
    is_list(edges) and is_map(node_map) and not is_struct(node_map) and is_list(opts) and
      Keyword.keyword?(opts) and
      Keyword.get(opts, :style, :straight) in @styles and
      Keyword.get(opts, :direction, :top_to_bottom) in @directions and
      waypoints?(Keyword.get(opts, :waypoints, %{})) and
      side_channels?(Keyword.get(opts, :side_channels, %{})) and
      is_struct(Keyword.get(opts, :reversed_ids, MapSet.new()), MapSet) and
      Enum.all?(
        edges,
        &match?(%Edge{source: s, target: t} when is_binary(s) and is_binary(t), &1)
      ) and
      Enum.all?(node_map, fn {id, node} -> is_binary(id) and positioned?(node) end)
  end

  defp side_channels?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {_id, bends} -> match?([_, _], bends) and points?(bends) end)

  defp side_channels?(_other), do: false

  defp waypoints?(map) when is_map(map) and not is_struct(map),
    do: Enum.all?(map, fn {_id, pts} -> points?(pts) end)

  defp waypoints?(_other), do: false

  defp points?(pts) when is_list(pts), do: Enum.all?(pts, &point?/1)
  defp points?(_other), do: false

  defp point?({x, y}), do: coord?(x) and coord?(y)
  defp point?(_other), do: false

  defp coord?(v), do: is_number(v) and v < 1.0e12 and v > -1.0e12

  defp positioned?(%PositionedNode{x: x, y: y, width: w, height: h}),
    do: coord?(x) and coord?(y) and coord?(w) and coord?(h)

  defp positioned?(_other), do: false

  defp do_route_edges(edges, node_map, opts) do
    style = Keyword.get(opts, :style, :straight)
    direction = Keyword.get(opts, :direction, :top_to_bottom)
    waypoints_map = Keyword.get(opts, :waypoints, %{})
    side_channels = Keyword.get(opts, :side_channels, %{})
    reversed_ids = Keyword.get(opts, :reversed_ids, MapSet.new())

    sorted_edges = Enum.sort_by(edges, fn edge -> edge.id end)
    parallel_meta = build_parallel_offsets(sorted_edges)
    loop_indices = build_self_loop_indices(sorted_edges)

    Enum.flat_map(sorted_edges, fn edge ->
      case {Map.get(node_map, edge.source), Map.get(node_map, edge.target)} do
        {%PositionedNode{} = src, %PositionedNode{} = tgt} ->
          reversed = MapSet.member?(reversed_ids, edge.id)

          routed =
            if edge.source == edge.target do
              idx = Map.get(loop_indices, edge.id, 0)
              route_self_loop(edge, src, idx, reversed)
            else
              case Map.fetch(side_channels, edge.id) do
                {:ok, bends} ->
                  route_pair(
                    edge,
                    src,
                    tgt,
                    bends,
                    0.0,
                    {:side_channel, style},
                    direction,
                    reversed
                  )

                :error ->
                  offset = Map.get(parallel_meta, edge.id, 0.0)
                  mid_points = Map.get(waypoints_map, edge.id, [])

                  route_pair(edge, src, tgt, mid_points, offset, style, direction, reversed)
              end
            end

          [routed]

        _missing ->
          []
      end
    end)
  end

  @doc """
  Returns bounding rectangles covering routed edge geometry, marker clearance
  and edge label extents so canvas bounds do not clip loops or labels.
  """
  @spec edge_bounds([RoutedEdge.t()], keyword()) :: [Geometry.rect()] | {:error, term()}
  def edge_bounds(routed_edges, opts \\ []) do
    if bounds_input?(routed_edges, opts) do
      do_edge_bounds(routed_edges, Keyword.get(opts, :marker_clearance, @marker_clearance) * 1.0)
    else
      {:error, {:invalid_argument, :edge_bounds, {routed_edges, opts}}}
    end
  end

  defp bounds_input?(edges, opts) do
    is_list(edges) and is_list(opts) and Keyword.keyword?(opts) and
      coord?(Keyword.get(opts, :marker_clearance, @marker_clearance)) and
      Enum.all?(edges, &routed?/1)
  end

  defp routed?(%RoutedEdge{points: pts, label: label, label_pos: pos}) do
    points?(pts) and (is_nil(label) or is_binary(label)) and (is_nil(pos) or point?(pos))
  end

  defp routed?(_other), do: false

  defp do_edge_bounds(routed_edges, clearance) do
    Enum.flat_map(routed_edges, fn %RoutedEdge{} = edge ->
      point_rects =
        Enum.map(edge.points, fn {px, py} ->
          %{
            x: px - clearance,
            y: py - clearance,
            width: clearance * 2.0,
            height: clearance * 2.0
          }
        end)

      label_rects =
        case {edge.label, edge.label_pos} do
          {lbl, {lx, ly}} when is_binary(lbl) and lbl != "" ->
            measure_opts = [
              font_size: 10.0,
              padding_x: 4.0,
              padding_y: 2.0,
              min_width: 8.0,
              min_height: 12.0
            ]

            {lw, lh} = Label.measure(Label.truncate(lbl, 40), measure_opts)
            [%{x: lx - lw / 2.0, y: ly - lh / 2.0, width: lw, height: lh}]

          _other ->
            []
        end

      point_rects ++ label_rects
    end)
  end

  defp build_parallel_offsets(sorted_edges) do
    sorted_edges
    |> Enum.reject(fn edge -> edge.source == edge.target end)
    |> Enum.group_by(fn edge ->
      if edge.source <= edge.target do
        {edge.source, edge.target}
      else
        {edge.target, edge.source}
      end
    end)
    |> Enum.reduce(%{}, fn {_pair, group}, acc ->
      count = length(group)

      if count <= 1 do
        acc
      else
        half = (count - 1) / 2.0

        group
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {edge, idx}, inner ->
          base = (idx - half) * @parallel_spacing
          signed = if edge.source <= edge.target, do: base, else: -base
          Map.put(inner, edge.id, signed)
        end)
      end
    end)
  end

  defp build_self_loop_indices(sorted_edges) do
    sorted_edges
    |> Enum.filter(fn edge -> edge.source == edge.target end)
    |> Enum.group_by(fn edge -> edge.source end)
    |> Enum.reduce(%{}, fn {_node_id, group}, acc ->
      group
      |> Enum.with_index()
      |> Enum.reduce(acc, fn {edge, idx}, inner -> Map.put(inner, edge.id, idx) end)
    end)
  end

  defp route_self_loop(edge, node, idx, reversed) do
    span = 26.0 + idx * @self_loop_step
    right_x = node.x + node.width
    top_y = node.y + node.height * 0.28
    bottom_y = node.y + node.height * 0.72
    cx = right_x + span
    cy1 = node.y - span * 0.35
    cy2 = node.y + node.height + span * 0.35

    start_pt = {right_x, top_y}
    c1 = {cx, cy1}
    c2 = {cx, cy2}
    end_pt = {right_x, bottom_y}

    path_d = "M #{fmt(start_pt)} C #{fmt(c1)} #{fmt(c2)} #{fmt(end_pt)}"

    label_pos =
      if has_label?(edge.label) do
        {right_x + span * 0.85, node.y + node.height / 2.0}
      else
        nil
      end

    %RoutedEdge{
      id: edge.id,
      source: edge.source,
      target: edge.target,
      points: [start_pt, c1, c2, end_pt],
      path_d: path_d,
      label: edge.label,
      label_pos: label_pos,
      kind: edge.kind,
      directed: edge.directed,
      reversed: reversed,
      meta: edge.meta
    }
  end

  defp route_pair(edge, src, tgt, waypoints, offset, style, direction, reversed) do
    src_rect = PositionedNode.rect(src)
    tgt_rect = PositionedNode.rect(tgt)
    src_center = Geometry.center(src_rect)
    tgt_center = Geometry.center(tgt_rect)

    {points, path_d, label_pos} =
      cond do
        style == {:side_channel, :orthogonal} ->
          route_orthogonal_channel(src_rect, tgt_rect, waypoints, direction, edge.label)

        style == :orthogonal ->
          route_orthogonal(src_rect, tgt_rect, waypoints, offset, direction, edge.label)

        waypoints != [] ->
          route_with_waypoints(src_rect, tgt_rect, waypoints, offset, style, edge.label)

        abs(offset) > 0.01 ->
          route_curved_offset(src_rect, tgt_rect, src_center, tgt_center, offset, edge.label)

        style == :bezier ->
          route_bezier(src_rect, tgt_rect, direction, edge.label)

        true ->
          start_pt = Geometry.clip_to_rect(src_rect, tgt_center)
          end_pt = Geometry.clip_to_rect(tgt_rect, src_center)
          pts = [start_pt, end_pt]
          {pts, polyline_path(pts), label_position_for_polyline(edge.label, pts)}
      end

    %RoutedEdge{
      id: edge.id,
      source: edge.source,
      target: edge.target,
      points: points,
      path_d: path_d,
      label: edge.label,
      label_pos: label_pos,
      kind: edge.kind,
      directed: edge.directed,
      reversed: reversed,
      meta: edge.meta
    }
  end

  # A side channel must stay a polyline. Smoothing or shifting its bends can
  # cut into the intermediate rows that the channel was chosen to avoid.
  defp route_orthogonal_channel(src_rect, tgt_rect, [{a, b}, {c, d}], direction, label) do
    {sx, sy} = Geometry.center(src_rect)
    {tx, ty} = Geometry.center(tgt_rect)

    {first, last} =
      if direction in [:top_to_bottom, :bottom_to_top],
        do: {{sx, b}, {tx, d}},
        else: {{a, sy}, {c, ty}}

    start_pt = Geometry.clip_to_rect(src_rect, first)
    end_pt = Geometry.clip_to_rect(tgt_rect, last)
    points = Geometry.simplify_polyline([start_pt, first, {a, b}, {c, d}, last, end_pt])
    {points, polyline_path(points), label_position_for_polyline(label, points)}
  end

  defp route_with_waypoints(src_rect, tgt_rect, waypoints, offset, style, label) do
    shifted_mid =
      if abs(offset) > 0.01 do
        Enum.map(waypoints, fn {wx, wy} -> {wx + offset * 0.5, wy} end)
      else
        waypoints
      end

    first_mid = hd(shifted_mid)
    last_mid = List.last(shifted_mid)
    start_pt = Geometry.clip_to_rect(src_rect, first_mid)
    end_pt = Geometry.clip_to_rect(tgt_rect, last_mid)
    pts = Geometry.simplify_polyline([start_pt | shifted_mid] ++ [end_pt])

    path_d =
      case style do
        :bezier -> smooth_polyline_path(pts)
        _other -> polyline_path(pts)
      end

    {pts, path_d, label_position_for_polyline(label, pts)}
  end

  defp route_curved_offset(src_rect, tgt_rect, {sx0, sy0}, {tx0, ty0}, offset, label) do
    dx = tx0 - sx0
    dy = ty0 - sy0
    len = max(:math.sqrt(max(dx * dx + dy * dy, 0.0)), 1.0)
    nx = -dy / len
    ny = dx / len
    ctrl = {(sx0 + tx0) / 2.0 + nx * offset, (sy0 + ty0) / 2.0 + ny * offset}

    start_pt = Geometry.clip_to_rect(src_rect, ctrl)
    end_pt = Geometry.clip_to_rect(tgt_rect, ctrl)
    {sx, sy} = start_pt
    {cx, cy} = ctrl
    {ex, ey} = end_pt

    path_d = "M #{fmt(start_pt)} Q #{fmt(ctrl)} #{fmt(end_pt)}"

    label_pos =
      if has_label?(label) do
        {0.25 * sx + 0.5 * cx + 0.25 * ex, 0.25 * sy + 0.5 * cy + 0.25 * ey}
      else
        nil
      end

    {[start_pt, ctrl, end_pt], path_d, label_pos}
  end

  defp route_orthogonal(src_rect, tgt_rect, waypoints, offset, direction, label) do
    vertical? = direction in [:top_to_bottom, :bottom_to_top]

    raw_pts =
      if vertical? do
        {sx, sy} = vertical_port(src_rect, tgt_rect, offset)
        {ex, ey} = vertical_port(tgt_rect, src_rect, offset)

        if waypoints == [] do
          mid_y = (sy + ey) / 2.0 + offset * 0.4
          [{sx, sy}, {sx, mid_y}, {ex, mid_y}, {ex, ey}]
        else
          shifted = Enum.map(waypoints, fn {wx, wy} -> {wx + offset * 0.5, wy} end)
          orthogonal_chain([{sx, sy} | shifted] ++ [{ex, ey}], :vertical)
        end
      else
        {sx, sy} = horizontal_port(src_rect, tgt_rect, offset)
        {ex, ey} = horizontal_port(tgt_rect, src_rect, offset)

        if waypoints == [] do
          mid_x = (sx + ex) / 2.0 + offset * 0.4
          [{sx, sy}, {mid_x, sy}, {mid_x, ey}, {ex, ey}]
        else
          shifted = Enum.map(waypoints, fn {wx, wy} -> {wx, wy + offset * 0.5} end)
          orthogonal_chain([{sx, sy} | shifted] ++ [{ex, ey}], :horizontal)
        end
      end

    pts = Geometry.simplify_polyline(raw_pts)
    {pts, polyline_path(pts), label_position_for_polyline(label, pts)}
  end

  # Inserts axis-aligned elbow bends between consecutive waypoints.
  defp orthogonal_chain([first | rest], axis) do
    {rev_pts, _last} =
      Enum.reduce(rest, {[first], first}, fn {nx, ny}, {acc, {px, py}} ->
        bends =
          if abs(nx - px) < 0.01 or abs(ny - py) < 0.01 do
            [{nx, ny}]
          else
            case axis do
              :vertical ->
                mid_y = (py + ny) / 2.0
                [{nx, ny}, {nx, mid_y}, {px, mid_y}]

              :horizontal ->
                mid_x = (px + nx) / 2.0
                [{nx, ny}, {mid_x, ny}, {mid_x, py}]
            end
          end

        {bends ++ acc, {nx, ny}}
      end)

    Enum.reverse(rev_pts)
  end

  defp route_bezier(src_rect, tgt_rect, direction, label) do
    {start_pt, end_pt, c1, c2} =
      case direction do
        dir when dir in [:top_to_bottom, :bottom_to_top] ->
          {sx, sy} = vertical_port(src_rect, tgt_rect, 0.0)
          {ex, ey} = vertical_port(tgt_rect, src_rect, 0.0)
          mid_y = (sy + ey) / 2.0
          {{sx, sy}, {ex, ey}, {sx, mid_y}, {ex, mid_y}}

        dir when dir in [:left_to_right, :right_to_left] ->
          {sx, sy} = horizontal_port(src_rect, tgt_rect, 0.0)
          {ex, ey} = horizontal_port(tgt_rect, src_rect, 0.0)
          mid_x = (sx + ex) / 2.0
          {{sx, sy}, {ex, ey}, {mid_x, sy}, {mid_x, ey}}
      end

    path_d = "M #{fmt(start_pt)} C #{fmt(c1)} #{fmt(c2)} #{fmt(end_pt)}"

    label_pos =
      if has_label?(label) do
        {sx, sy} = start_pt
        {c1x, c1y} = c1
        {c2x, c2y} = c2
        {ex, ey} = end_pt

        {
          0.125 * sx + 0.375 * c1x + 0.375 * c2x + 0.125 * ex,
          0.125 * sy + 0.375 * c1y + 0.375 * c2y + 0.125 * ey
        }
      else
        nil
      end

    {[start_pt, c1, c2, end_pt], path_d, label_pos}
  end

  defp vertical_port(from_rect, to_rect, offset) do
    {fcx, fcy} = Geometry.center(from_rect)
    {_tcx, tcy} = Geometry.center(to_rect)
    max_shift = from_rect.width * 0.35
    px = fcx + max(-max_shift, min(max_shift, offset * 0.5))

    if tcy >= fcy do
      {px, from_rect.y + from_rect.height}
    else
      {px, from_rect.y}
    end
  end

  defp horizontal_port(from_rect, to_rect, offset) do
    {fcx, fcy} = Geometry.center(from_rect)
    {tcx, _tcy} = Geometry.center(to_rect)
    max_shift = from_rect.height * 0.35
    py = fcy + max(-max_shift, min(max_shift, offset * 0.5))

    if tcx >= fcx do
      {from_rect.x + from_rect.width, py}
    else
      {from_rect.x, py}
    end
  end

  defp polyline_path([]), do: ""
  defp polyline_path([pt]), do: "M #{fmt(pt)}"

  defp polyline_path([first | rest]) do
    tail = Enum.map_join(rest, " ", fn pt -> "L #{fmt(pt)}" end)
    "M #{fmt(first)} " <> tail
  end

  # Smooth quadratic spline through intermediate midpoints for multi-segment edges.
  defp smooth_polyline_path(points) when length(points) <= 2, do: polyline_path(points)

  defp smooth_polyline_path([first, second, third]) do
    "M #{fmt(first)} Q #{fmt(second)} #{fmt(third)}"
  end

  defp smooth_polyline_path([first | rest]) do
    segments = build_quad_segments(rest, [])
    "M #{fmt(first)} " <> Enum.join(segments, " ")
  end

  defp build_quad_segments([ctrl, last], acc) do
    Enum.reverse(["Q #{fmt(ctrl)} #{fmt(last)}" | acc])
  end

  defp build_quad_segments([ctrl, next | rest], acc) do
    {cx, cy} = ctrl
    {nx, ny} = next
    mid = {(cx + nx) / 2.0, (cy + ny) / 2.0}
    build_quad_segments([next | rest], ["Q #{fmt(ctrl)} #{fmt(mid)}" | acc])
  end

  defp label_position_for_polyline(label, pts) do
    if has_label?(label) do
      {{mx, my}, {nx, ny}} = Geometry.polyline_midpoint(pts)
      {mx + nx * @label_offset, my + ny * @label_offset}
    else
      nil
    end
  end

  defp has_label?(label) when is_binary(label), do: String.trim(label) != ""
  defp has_label?(_other), do: false

  defp fmt({x, y}) do
    Geometry.format_number(x) <> " " <> Geometry.format_number(y)
  end
end
