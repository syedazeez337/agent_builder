defmodule AB.Graph.Layout.Treemap do
  @moduledoc """
  Bruls-Huizing-van Wijk squarified treemap layout for size and churn views.

  Uses iterative bottom-up hierarchy aggregation and an explicit placement worklist
  so nested cluster hierarchies stay O(1) on the call stack and respect
  `AB.Graph.Budget.max_depth`. Positive weights are normalized before area
  scaling so tiny proportional weights keep exact areas, and a `0` header height
  reserves zero header space.
  """

  @behaviour AB.Graph.Layout

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Layout
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.Result

  @epsilon 1.0e-9

  @doc "Runs the squarified treemap layout with default options."
  @spec layout(Graph.t()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph), do: layout(graph, [])

  @doc """
  Computes a deterministic squarified treemap layout for `graph`.

  Options:

    * `:width` - output canvas width (default `960.0`)
    * `:height` - output canvas height (default `600.0`)
    * `:padding` - outer canvas margin (default `8.0`)
    * `:inner_padding` - inner padding inside cluster boxes (default `4.0`)
    * `:header_height` - header band height for cluster labels (default `20.0`)
    * `:size_key` - node size metric; `:weight` (default) uses `node.weight`,
      any other atom reads `node.meta[size_key]` falling back to `node.weight`
    * `:heat_key` - node churn metric; `:churn` (default) uses `node.churn` or
      `node.meta[:churn]`, any other atom reads `node.meta[heat_key]`
    * `:budget` / `:max_depth` - enforces maximum cluster nesting depth
  """
  @impl AB.Graph.Layout
  @spec layout(Graph.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph, opts) do
    Layout.checked(graph, opts, fn budget ->
      with {:ok, config} <- parse_opts(opts, budget),
           {:ok, weights, churns} <- extract_metrics(graph, config),
           {:ok, root_items} <- build_hierarchy(graph, weights, config.max_depth) do
        do_layout(graph, root_items, weights, churns, config)
      end
    end)
  end

  defp do_layout(graph, root_items, weights, churns, config) do
    if map_size(graph.nodes) == 0 do
      {:ok,
       %Result{
         layout: :treemap,
         width: config.width,
         height: config.height,
         nodes: [],
         edges: [],
         clusters: [],
         meta: %{total_weight: 0.0, max_churn: 0.0}
       }}
    else
      max_churn =
        churns
        |> Map.values()
        |> Enum.reject(&is_nil/1)
        |> Enum.max(fn -> 0.0 end)

      heats =
        Map.new(churns, fn
          {id, nil} -> {id, nil}
          {id, _val} when max_churn <= 0.0 -> {id, 0.0}
          {id, val} -> {id, Float.round(val / max_churn, 4)}
        end)

      inner_w = max(config.width - config.padding * 2.0, 0.0)
      inner_h = max(config.height - config.padding * 2.0, 0.0)
      root_rect = %{x: config.padding, y: config.padding, width: inner_w, height: inner_h}

      {pos_nodes, pos_clusters} =
        layout_worklist([{root_items, root_rect, 0}], heats, churns, config, [], [])

      total_weight =
        weights |> Map.values() |> Enum.reduce(0.0, fn w, acc -> acc + w end)

      {:ok,
       %Result{
         layout: :treemap,
         width: config.width,
         height: config.height,
         nodes: Enum.sort_by(pos_nodes, fn n -> n.id end),
         edges: [],
         clusters: Enum.sort_by(pos_clusters, fn c -> {c.depth, c.id} end),
         meta: %{
           total_weight: Float.round(total_weight, 4),
           max_churn: Float.round(max_churn, 4)
         }
       }}
    end
  end

  defp extract_metrics(graph, config) do
    nodes = Graph.nodes(graph)
    max_w = Budget.max_weight()
    max_ch = Budget.max_churn()

    Enum.reduce_while(nodes, {:ok, %{}, %{}}, fn node, {:ok, w_acc, c_acc} ->
      raw_weight =
        if config.size_key == :weight do
          node.weight
        else
          Map.get(node.meta, config.size_key, node.weight)
        end

      raw_churn =
        if config.heat_key == :churn do
          if is_nil(node.churn), do: Map.get(node.meta, :churn), else: node.churn
        else
          Map.get(node.meta, config.heat_key)
        end

      with {:ok, weight} <-
             Budget.bounded_float(raw_weight, 0, max_w, {:invalid_weight, node.id, raw_weight}),
           {:ok, churn} <- validate_opt_churn(node.id, raw_churn, max_ch) do
        {:cont, {:ok, Map.put(w_acc, node.id, weight), Map.put(c_acc, node.id, churn)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_opt_churn(_id, nil, _max_ch), do: {:ok, nil}

  defp validate_opt_churn(id, val, max_ch) do
    Budget.bounded_float(val, 0, max_ch, {:invalid_churn, id, val})
  end

  # Builds nested cluster hierarchy bottom-up by depth to avoid stack recursion.
  defp build_hierarchy(graph, weights, max_depth) do
    clusters = graph.clusters
    nodes = Graph.nodes(graph)
    nodes_by_cluster = Enum.group_by(nodes, fn node -> node.cluster end)

    with {:ok, depths} <- compute_cluster_depths(clusters, max_depth) do
      children_by_parent =
        clusters
        |> Map.values()
        |> Enum.group_by(fn cluster ->
          if cluster.parent != nil and Map.has_key?(clusters, cluster.parent) do
            cluster.parent
          else
            nil
          end
        end)

      ordered_cids =
        clusters
        |> Map.keys()
        |> Enum.sort_by(fn id -> {-Map.fetch!(depths, id), id} end)

      cluster_items_map =
        Enum.reduce(ordered_cids, %{}, fn cid, acc ->
          cluster = Map.fetch!(clusters, cid)

          sub_clusters =
            children_by_parent
            |> Map.get(cid, [])
            |> Enum.flat_map(fn child ->
              case Map.fetch(acc, child.id) do
                {:ok, item} -> [item]
                :error -> []
              end
            end)

          sub_nodes =
            nodes_by_cluster
            |> Map.get(cid, [])
            |> Enum.map(&make_leaf_item(&1, weights))

          children = sort_items(sub_clusters ++ sub_nodes)

          if children == [] do
            acc
          else
            total = Enum.reduce(children, 0.0, fn item, s -> s + item.weight end)

            item = %{
              type: :cluster,
              id: cluster.id,
              cluster: cluster,
              weight: total,
              children: children
            }

            Map.put(acc, cid, item)
          end
        end)

      root_clusters =
        children_by_parent
        |> Map.get(nil, [])
        |> Enum.flat_map(fn c ->
          case Map.fetch(cluster_items_map, c.id) do
            {:ok, item} -> [item]
            :error -> []
          end
        end)

      root_nodes =
        nodes_by_cluster
        |> Map.get(nil, [])
        |> Enum.map(&make_leaf_item(&1, weights))

      {:ok, sort_items(root_clusters ++ root_nodes)}
    end
  end

  defp make_leaf_item(node, weights) do
    %{type: :node, id: node.id, node: node, weight: Map.fetch!(weights, node.id)}
  end

  defp sort_items(items) do
    Enum.sort_by(items, fn item ->
      type_rank = if item.type == :cluster, do: 0, else: 1
      {-item.weight, type_rank, item.id}
    end)
  end

  defp compute_cluster_depths(clusters, max_depth) do
    ids = clusters |> Map.keys() |> Enum.sort()

    Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, depths} ->
      if Map.has_key?(depths, id) do
        {:cont, {:ok, depths}}
      else
        case trace_depth(id, clusters, depths, [], max_depth) do
          {:ok, next_d} -> {:cont, {:ok, next_d}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
  end

  defp trace_depth(curr, clusters, depths, trail, max_depth) do
    if Map.has_key?(depths, curr) do
      assign_trail_depths(trail, Map.fetch!(depths, curr), depths, max_depth)
    else
      case Map.fetch!(clusters, curr).parent do
        parent_id when is_binary(parent_id) ->
          if Map.has_key?(clusters, parent_id) do
            trace_depth(parent_id, clusters, depths, [curr | trail], max_depth)
          else
            assign_trail_depths([curr | trail], -1, depths, max_depth)
          end

        nil ->
          assign_trail_depths([curr | trail], -1, depths, max_depth)
      end
    end
  end

  defp assign_trail_depths(trail, base_depth, depths, max_depth) do
    Enum.reduce_while(trail, {:ok, depths, base_depth}, fn cid, {:ok, dmap, prev_d} ->
      d = prev_d + 1

      if d > max_depth do
        {:halt, {:error, {:budget_exceeded, :max_depth, d, max_depth}}}
      else
        {:cont, {:ok, Map.put(dmap, cid, d), d}}
      end
    end)
    |> case do
      {:ok, dmap, _last} -> {:ok, dmap}
      {:error, reason} -> {:error, reason}
    end
  end

  # Explicit stack worklist keeps placement tail-recursive at arbitrary depth.
  defp layout_worklist([], _heats, _churns, _config, nodes_acc, clusters_acc) do
    {nodes_acc, clusters_acc}
  end

  defp layout_worklist([{items, rect, depth} | stack], heats, churns, config, n_acc, c_acc) do
    {positive, zeros} = Enum.split_with(items, fn item -> item.weight > 0.0 end)

    placed_positive =
      if positive == [] or rect.width <= @epsilon or rect.height <= @epsilon do
        Enum.map(positive, fn item ->
          {item, %{x: rect.x, y: rect.y, width: 0.0, height: 0.0}}
        end)
      else
        # Normalize positive weights first so very small proportional weights keep exact areas.
        max_w = positive |> Enum.map(& &1.weight) |> Enum.max()
        norm_items = Enum.map(positive, fn item -> {item, item.weight / max_w} end)
        total_norm = Enum.reduce(norm_items, 0.0, fn {_item, nw}, s -> s + nw end)
        scale = rect.width * rect.height / total_norm
        scaled = Enum.map(norm_items, fn {item, nw} -> {item, nw * scale} end)
        squarify(scaled, rect)
      end

    placed_zeros =
      Enum.map(zeros, fn item ->
        {item, %{x: rect.x, y: rect.y, width: 0.0, height: 0.0}}
      end)

    all_placed = placed_positive ++ placed_zeros

    {next_n, next_c, next_stack} =
      Enum.reduce(all_placed, {n_acc, c_acc, stack}, fn {item, item_rect}, {na, ca, st} ->
        case item do
          %{type: :node, node: node, weight: weight} ->
            pnode = %PositionedNode{
              id: node.id,
              label: node.label,
              x: item_rect.x,
              y: item_rect.y,
              width: item_rect.width,
              height: item_rect.height,
              kind: node.kind,
              cluster: node.cluster,
              weight: weight,
              churn: Map.get(churns, node.id),
              heat: Map.get(heats, node.id),
              href: node.href,
              meta: node.meta
            }

            {[pnode | na], ca, st}

          %{type: :cluster, cluster: cluster, children: children} ->
            pcluster = %PositionedCluster{
              id: cluster.id,
              label: cluster.label,
              x: item_rect.x,
              y: item_rect.y,
              width: item_rect.width,
              height: item_rect.height,
              parent: cluster.parent,
              kind: cluster.kind,
              depth: depth,
              meta: cluster.meta
            }

            inner = cluster_inner_rect(item_rect, config.inner_padding, config.header_height)
            {na, [pcluster | ca], [{children, inner, depth + 1} | st]}
        end
      end)

    layout_worklist(next_stack, heats, churns, config, next_n, next_c)
  end

  defp cluster_inner_rect(rect, inner_padding, header_height) do
    pad = min(inner_padding, min(rect.width, rect.height) / 4.0)
    avail_h = max(rect.height - pad * 2.0, 0.0)

    hdr =
      cond do
        header_height <= 0.0 -> 0.0
        avail_h >= header_height + 12.0 -> header_height
        true -> min(header_height, avail_h * 0.35)
      end

    %{
      x: rect.x + pad,
      y: rect.y + pad + hdr,
      width: max(rect.width - pad * 2.0, 0.0),
      height: max(avail_h - hdr, 0.0)
    }
  end

  defp squarify([], _rect), do: []

  defp squarify(scaled_items, rect) do
    pack_row(scaled_items, [], 0.0, nil, nil, rect, [])
  end

  defp pack_row([], row, sum, _r_min, _r_max, rect, acc) do
    {placed, _remaining} = commit_row(row, sum, rect, true)
    Enum.reverse(Enum.reverse(placed) ++ acc)
  end

  defp pack_row([{_item, area} = first | rest], [], _sum, _r_min, _r_max, rect, acc) do
    pack_row(rest, [first], area, area, area, rect, acc)
  end

  defp pack_row([{_item, area} = next | rest], row, sum, r_min, r_max, rect, acc) do
    short = min(rect.width, rect.height)
    curr_worst = worst_ratio(sum, r_min, r_max, short)
    next_sum = sum + area
    next_min = min(r_min, area)
    next_max = max(r_max, area)
    next_worst = worst_ratio(next_sum, next_min, next_max, short)

    if next_worst <= curr_worst do
      pack_row(rest, [next | row], next_sum, next_min, next_max, rect, acc)
    else
      {placed, remaining} = commit_row(row, sum, rect, false)
      pack_row([next | rest], [], 0.0, nil, nil, remaining, Enum.reverse(placed) ++ acc)
    end
  end

  # Inputs are bounded (weights >= 1.0e-12 after flushing, canvas <= 1.0e6), so the
  # denominators stay normal floats; the floor below is a second line of defence.
  @min_denominator 1.0e-200

  defp worst_ratio(sum, r_min, r_max, short) do
    s2 = sum * sum
    w2 = short * short

    if short <= @epsilon or sum <= 0.0 or r_min <= 0.0 or s2 < @min_denominator or
         w2 * r_min < @min_denominator do
      1.0e18
    else
      max(w2 * r_max / s2, s2 / (w2 * r_min))
    end
  end

  defp commit_row(row_rev, sum, rect, final_row?) do
    items = Enum.reverse(row_rev)

    if rect.width >= rect.height do
      col_w =
        cond do
          final_row? -> rect.width
          rect.height <= @epsilon -> 0.0
          true -> min(sum / rect.height, rect.width)
        end

      placed = stack_vertical(items, sum, rect.x, rect.y, col_w, rect.height)

      remaining = %{
        x: rect.x + col_w,
        y: rect.y,
        width: max(rect.width - col_w, 0.0),
        height: rect.height
      }

      {placed, remaining}
    else
      row_h =
        cond do
          final_row? -> rect.height
          rect.width <= @epsilon -> 0.0
          true -> min(sum / rect.width, rect.height)
        end

      placed = stack_horizontal(items, sum, rect.x, rect.y, rect.width, row_h)

      remaining = %{
        x: rect.x,
        y: rect.y + row_h,
        width: rect.width,
        height: max(rect.height - row_h, 0.0)
      }

      {placed, remaining}
    end
  end

  defp stack_vertical(items, sum, x, y, col_w, total_h) do
    limit_y = y + total_h
    count = length(items)

    {placed_rev, _cursor} =
      items
      |> Enum.with_index(1)
      |> Enum.reduce({[], y}, fn {{item, area}, idx}, {acc, cy} ->
        h =
          cond do
            idx == count -> max(limit_y - cy, 0.0)
            sum <= 0.0 -> 0.0
            true -> min(area / sum * total_h, max(limit_y - cy, 0.0))
          end

        rect = %{x: x, y: cy, width: col_w, height: h}
        {[{item, rect} | acc], cy + h}
      end)

    Enum.reverse(placed_rev)
  end

  defp stack_horizontal(items, sum, x, y, total_w, row_h) do
    limit_x = x + total_w
    count = length(items)

    {placed_rev, _cursor} =
      items
      |> Enum.with_index(1)
      |> Enum.reduce({[], x}, fn {{item, area}, idx}, {acc, cx} ->
        w =
          cond do
            idx == count -> max(limit_x - cx, 0.0)
            sum <= 0.0 -> 0.0
            true -> min(area / sum * total_w, max(limit_x - cx, 0.0))
          end

        rect = %{x: cx, y: y, width: w, height: row_h}
        {[{item, rect} | acc], cx + w}
      end)

    Enum.reverse(placed_rev)
  end

  defp parse_opts(opts, budget) do
    max_c = Budget.max_coordinate()

    with {:ok, width} <- validate_pos_num(:width, Keyword.get(opts, :width, 960.0), max_c),
         {:ok, height} <- validate_pos_num(:height, Keyword.get(opts, :height, 600.0), max_c),
         {:ok, padding} <-
           validate_non_neg_num(:padding, Keyword.get(opts, :padding, 8.0), 10_000.0),
         {:ok, inner_padding} <-
           validate_non_neg_num(
             :inner_padding,
             Keyword.get(opts, :inner_padding, 4.0),
             10_000.0
           ),
         {:ok, header_height} <-
           validate_non_neg_num(
             :header_height,
             Keyword.get(opts, :header_height, 20.0),
             10_000.0
           ),
         {:ok, size_key} <- validate_atom(:size_key, Keyword.get(opts, :size_key, :weight)),
         {:ok, heat_key} <- validate_atom(:heat_key, Keyword.get(opts, :heat_key, :churn)) do
      {:ok,
       %{
         width: width,
         height: height,
         padding: padding,
         inner_padding: inner_padding,
         header_height: header_height,
         size_key: size_key,
         heat_key: heat_key,
         max_depth: budget.max_depth
       }}
    end
  end

  defp validate_pos_num(key, val, max_val) do
    Budget.positive_float(val, max_val, {:invalid_option, key, val})
  end

  defp validate_non_neg_num(key, val, max_val) do
    Budget.bounded_float(val, 0, max_val, {:invalid_option, key, val})
  end

  defp validate_atom(_key, val) when is_atom(val), do: {:ok, val}
  defp validate_atom(key, val), do: {:error, {:invalid_option, key, val}}
end
