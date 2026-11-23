defmodule AB.Graph.Clustering do
  @moduledoc """
  Cross-platform clustering by application, directory or custom key, plus
  bounding-box calculation for laid-out clusters.

  Directory paths with Windows backslashes, drive letters, UNC prefixes,
  duplicate slashes or mixed case normalize consistently across Windows,
  macOS and Linux. Path byte size, directory depth and cluster counts are
  enforced against `AB.Graph.Budget` before prefix clusters are allocated.
  """

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Cluster
  alias AB.Graph.Geometry
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Node

  @max_path_bytes 4_096
  @max_box_padding 10_000.0
  @max_kind_bytes 128

  @typedoc "Supported clustering strategies."
  @type strategy :: :app | :directory | {:meta, atom()} | (Node.t() -> String.t() | nil)

  @doc "Returns the maximum accepted path byte length before segment scanning."
  @spec max_path_bytes() :: pos_integer()
  def max_path_bytes, do: @max_path_bytes

  @doc """
  Groups nodes in `graph` into clusters derived from `strategy`.

  Supported strategies:

    * `:app` - groups by `node.meta[:app]` (or `:app_key` option)
    * `:directory` - groups by the parent directory of `node.meta[:path]`
      (or `:path_key` option), normalizing Windows and POSIX paths
    * `{:meta, key}` - groups by `node.meta[key]`
    * `fun/1` - calls `fun.(node)` and groups nodes sharing a non-empty string

  Options:

    * `:depth` - `:all` (default) or a positive integer limiting directory segments
    * `:nested` - boolean, default `true` for `:directory` to create parent clusters
    * `:case_sensitive` - boolean, default `true`; when `false`, directory segments
      match case-insensitively (useful for Windows and default macOS paths)
    * `:is_directory` - boolean, default `false`; treats `:path` values as directories
    * `:path_key` - metadata key for `:directory`, default `:path`
    * `:app_key` - metadata key for `:app`, default `:app`
    * `:preserve_existing` - boolean, default `false`; keeps existing node cluster
      assignments when no cluster is derived
    * `:budget` / budget limit overrides (`:max_clusters`, `:max_depth`,
      `:max_id_bytes`, `:max_label_bytes`) - enforced before allocating prefixes
  """
  @spec cluster_by(Graph.t(), strategy(), keyword()) :: {:ok, Graph.t()} | {:error, term()}
  def cluster_by(graph, strategy, opts \\ [])

  def cluster_by(%Graph{} = graph, strategy, opts) do
    with :ok <- validate_opts(opts),
         {:ok, budget} <- Budget.from_opts(opts),
         :ok <- validate_strategy(strategy),
         :ok <- Graph.validate(graph, budget: budget),
         {:ok, clustered} <- do_cluster_by(graph, strategy, opts, budget),
         :ok <- Graph.validate(clustered, budget: budget) do
      {:ok, clustered}
    end
  end

  def cluster_by(other, _strategy, _opts), do: {:error, {:invalid_graph, other}}

  @doc """
  Normalizes a file path across Windows and POSIX conventions and returns its
  directory segments. Root markers and unresolved parent segments are retained.

  Returns `["."]` when the path has no parent directory. Rejects paths exceeding
  `max_path_bytes/0`, invalid UTF-8 paths, and directory chains deeper than
  `budget.max_depth` before any prefix clusters are allocated.
  """
  @spec directory_segments(String.t(), keyword()) :: [String.t()] | {:error, term()}
  def directory_segments(path, opts \\ [])

  def directory_segments(path, opts) when is_binary(path) and is_list(opts) do
    with :ok <- check_keyword(opts),
         {:ok, budget} <- Budget.from_opts(opts),
         :ok <- validate_depth(Keyword.get(opts, :depth, :all)),
         :ok <- validate_bool(:is_directory, Keyword.get(opts, :is_directory, false)),
         :ok <- validate_path_input(path) do
      segments_for(
        path,
        Keyword.get(opts, :is_directory, false),
        Keyword.get(opts, :depth, :all),
        budget.max_depth
      )
    end
  end

  def directory_segments(path, opts),
    do: {:error, {:invalid_argument, :directory_segments, {path, opts}}}

  defp segments_for(path, is_dir, depth, max_depth) do
    trimmed = String.trim(path)
    ends_with_sep? = String.ends_with?(trimmed, "/") or String.ends_with?(trimmed, "\\")
    {root, tail} = split_root(trimmed)
    rev_segments = scan_collapsed_segments(tail, root)

    dirs =
      case rev_segments do
        [segment | rest] when not is_dir and not ends_with_sep? and segment != ".." -> rest
        segments -> segments
      end

    dir_segments =
      case {root, Enum.reverse(dirs)} do
        {nil, []} -> ["."]
        {nil, segments} -> segments
        {root, segments} -> [root | segments]
      end

    limited =
      case depth do
        :all -> dir_segments
        n -> Enum.take(dir_segments, n)
      end

    actual_depth = max(length(limited) - 1, 0)

    if actual_depth > max_depth do
      {:error, {:budget_exceeded, :max_depth, actual_depth, max_depth}}
    else
      limited
    end
  end

  # Single-pass bounded scan over POSIX and Windows separators that collapses `.`
  # and `..` without allocating intermediate normalized path copies.
  defp scan_collapsed_segments(bin, root) do
    scan_loop(bin, 0, 0, byte_size(bin), [], not is_nil(root))
  end

  defp scan_loop(bin, seg_start, pos, total, stack, rooted?) when pos == total do
    push_segment(bin, seg_start, pos - seg_start, stack, rooted?)
  end

  defp scan_loop(bin, seg_start, pos, total, stack, rooted?) do
    byte = :binary.at(bin, pos)

    if byte == ?/ or byte == ?\\ do
      next_stack = push_segment(bin, seg_start, pos - seg_start, stack, rooted?)
      scan_loop(bin, pos + 1, pos + 1, total, next_stack, rooted?)
    else
      scan_loop(bin, seg_start, pos + 1, total, stack, rooted?)
    end
  end

  defp push_segment(_bin, _start, 0, stack, _rooted?), do: stack

  defp push_segment(bin, start, len, stack, rooted?) do
    case :binary.part(bin, start, len) do
      "." -> stack
      ".." -> pop_parent(stack, rooted?)
      seg -> [seg | stack]
    end
  end

  defp pop_parent([segment | rest], _rooted?) when segment != "..", do: rest
  defp pop_parent(stack, true), do: stack
  defp pop_parent(stack, false), do: [".." | stack]

  defp split_root(<<letter, ?:, sep, rest::binary>>)
       when letter in ?A..?Z or letter in ?a..?z do
    if separator?(sep), do: {<<letter, ?:>>, rest}, else: {nil, <<letter, ?:, sep, rest::binary>>}
  end

  defp split_root(<<a, b, _::binary>> = path) when a in [?/, ?\\] and b in [?/, ?\\] do
    case Regex.run(~r|\A[/\\]{2}([^/\\]+)[/\\]+([^/\\]+)(.*)\z|s, path, capture: :all_but_first) do
      [server, share, tail] -> {"//" <> server <> "/" <> share, tail}
      nil -> {"/", path}
    end
  end

  defp split_root(<<sep, rest::binary>>) when sep in [?/, ?\\], do: {"/", rest}
  defp split_root(path), do: {nil, path}

  defp separator?(byte), do: byte in [?/, ?\\]

  defp append_path("", segment), do: segment
  defp append_path("/", segment), do: "/" <> segment
  defp append_path(parent, segment), do: parent <> "/" <> segment

  defp check_keyword(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:invalid_options, opts}}
  end

  @doc """
  Computes padded bounding boxes for all clusters that contain positioned nodes.

  Nested clusters are computed bottom-up so every parent box encloses its member
  nodes and all child cluster boxes. Coordinates above the canvas limit return
  a tagged `:max_canvas` budget error.
  """
  @spec compute_boxes(%{String.t() => Cluster.t()}, [PositionedNode.t()], keyword()) ::
          [PositionedCluster.t()] | {:error, term()}
  def compute_boxes(clusters, positioned_nodes, opts \\ []) do
    with :ok <- validate_boxes_input(clusters, positioned_nodes, opts),
         {:ok, padding} <-
           validate_box_num(:cluster_padding, Keyword.get(opts, :cluster_padding, 16.0)),
         {:ok, header} <-
           validate_box_num(:cluster_header, Keyword.get(opts, :cluster_header, 22.0)) do
      do_compute_boxes(clusters, positioned_nodes, padding, header)
    end
  end

  defp validate_boxes_input(clusters, nodes, opts) do
    reason = {:invalid_argument, :compute_boxes, {clusters, nodes, opts}}

    if is_map(clusters) and not is_struct(clusters) and is_list(nodes) and
         Keyword.keyword?(opts) and Enum.all?(clusters, &match?({id, %Cluster{id: id}}, &1)) do
      validate_positioned_nodes(nodes, reason)
    else
      {:error, reason}
    end
  end

  defp validate_positioned_nodes([], _reason), do: :ok

  defp validate_positioned_nodes(
         [%PositionedNode{x: x, y: y, width: w, height: h} | rest],
         reason
       ) do
    min = -Budget.max_canvas()

    with :ok <- Budget.check_canvas(x, min, reason),
         :ok <- Budget.check_canvas(y, min, reason),
         :ok <- Budget.check_canvas(w, min, reason),
         :ok <- Budget.check_canvas(h, min, reason) do
      validate_positioned_nodes(rest, reason)
    end
  end

  defp validate_positioned_nodes(_other, reason), do: {:error, reason}

  defp validate_box_num(key, value) do
    Budget.bounded_float(value, 0, @max_box_padding, {:invalid_option, key, value})
  end

  defp do_compute_boxes(clusters, positioned_nodes, padding, header) do
    if map_size(clusters) == 0 do
      []
    else
      depths = compute_depths(clusters)

      nodes_by_cluster =
        Enum.group_by(positioned_nodes, fn node -> node.cluster end)

      children_by_parent =
        clusters
        |> Map.values()
        |> Enum.group_by(fn cluster -> cluster.parent end)

      # Process deepest clusters first so parent boxes include child cluster boxes.
      ordered_ids =
        clusters
        |> Map.keys()
        |> Enum.sort_by(fn id -> {-Map.fetch!(depths, id), id} end)

      boxes_map =
        Enum.reduce(ordered_ids, %{}, fn id, acc ->
          cluster = Map.fetch!(clusters, id)
          node_rects = nodes_by_cluster |> Map.get(id, []) |> Enum.map(&PositionedNode.rect/1)

          child_rects =
            children_by_parent
            |> Map.get(id, [])
            |> Enum.flat_map(fn child ->
              case Map.fetch(acc, child.id) do
                {:ok, box} -> [PositionedCluster.rect(box)]
                :error -> []
              end
            end)

          all_rects = node_rects ++ child_rects

          if all_rects == [] do
            acc
          else
            raw = Geometry.bounds_of_rects(all_rects)
            padded = Geometry.pad_rect(raw, padding + header, padding, padding, padding)

            box = %PositionedCluster{
              id: cluster.id,
              label: cluster.label,
              x: padded.x,
              y: padded.y,
              width: padded.width,
              height: padded.height,
              parent: cluster.parent,
              kind: cluster.kind,
              depth: Map.fetch!(depths, id),
              meta: cluster.meta
            }

            Map.put(acc, id, box)
          end
        end)

      boxes_map
      |> Map.values()
      |> Enum.sort_by(fn box -> {box.depth, box.id} end)
    end
  end

  defp do_cluster_by(graph, :directory, opts, budget) do
    path_key = Keyword.get(opts, :path_key, :path)
    nested = Keyword.get(opts, :nested, true)
    case_sensitive = Keyword.get(opts, :case_sensitive, true)
    preserve_existing = Keyword.get(opts, :preserve_existing, false)
    is_dir = Keyword.get(opts, :is_directory, false)
    depth = Keyword.get(opts, :depth, :all)

    existing_ids =
      if preserve_existing, do: graph.clusters |> Map.keys() |> MapSet.new(), else: MapSet.new()

    init = {:ok, %{}, %{}, MapSet.size(existing_ids)}
    sorted_nodes = Graph.nodes(graph)

    Enum.reduce_while(sorted_nodes, init, fn node, {:ok, clusters_acc, nodes_acc, total} ->
      case extract_path(Map.get(node.meta, path_key)) do
        {:ok, nil} ->
          updated = if preserve_existing, do: node, else: %{node | cluster: nil}
          {:cont, {:ok, clusters_acc, Map.put(nodes_acc, node.id, updated), total}}

        {:ok, path} ->
          with segments when is_list(segments) <-
                 segments_for(path, is_dir, depth, budget.max_depth),
               {:ok, cluster_id, next_clusters, next_total} <-
                 ensure_dir_clusters(
                   clusters_acc,
                   existing_ids,
                   total,
                   segments,
                   nested,
                   case_sensitive,
                   budget
                 ) do
            updated = %{node | cluster: cluster_id}
            {:cont, {:ok, next_clusters, Map.put(nodes_acc, node.id, updated), next_total}}
          else
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> finalize_clustered(graph, preserve_existing)
  end

  defp do_cluster_by(graph, strategy, opts, budget) do
    preserve_existing = Keyword.get(opts, :preserve_existing, false)
    case_sensitive = Keyword.get(opts, :case_sensitive, true)
    app_key = Keyword.get(opts, :app_key, :app)

    {prefix, kind, extractor} =
      case strategy do
        :app ->
          {"app:", :app, fn node -> extract_key(Map.get(node.meta, app_key), budget) end}

        {:meta, key} ->
          {"#{key}:", key, fn node -> extract_key(Map.get(node.meta, key), budget) end}

        fun when is_function(fun, 1) ->
          {"group:", :group, fn node -> extract_key(fun.(node), budget) end}
      end

    existing_ids =
      if preserve_existing, do: graph.clusters |> Map.keys() |> MapSet.new(), else: MapSet.new()

    init = {:ok, %{}, %{}, MapSet.size(existing_ids)}
    sorted_nodes = Graph.nodes(graph)

    Enum.reduce_while(sorted_nodes, init, fn node, {:ok, clusters_acc, nodes_acc, total} ->
      case extractor.(node) do
        {:ok, nil} ->
          updated = if preserve_existing, do: node, else: %{node | cluster: nil}
          {:cont, {:ok, clusters_acc, Map.put(nodes_acc, node.id, updated), total}}

        {:ok, raw_key} ->
          norm_key = if case_sensitive, do: raw_key, else: String.downcase(raw_key)
          cluster_id = prefix <> norm_key

          if Map.has_key?(clusters_acc, cluster_id) do
            updated = %{node | cluster: cluster_id}
            {:cont, {:ok, clusters_acc, Map.put(nodes_acc, node.id, updated), total}}
          else
            cluster = %Cluster{
              id: cluster_id,
              label: raw_key,
              parent: nil,
              kind: kind,
              meta: %{}
            }

            case put_cluster_bounded(clusters_acc, existing_ids, total, cluster, budget) do
              {:ok, next_clusters, next_total} ->
                updated = %{node | cluster: cluster_id}
                {:cont, {:ok, next_clusters, Map.put(nodes_acc, node.id, updated), next_total}}

              {:error, reason} ->
                {:halt, {:error, reason}}
            end
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> finalize_clustered(graph, preserve_existing)
  end

  defp finalize_clustered({:ok, new_clusters, updated_nodes, _total}, graph, preserve_existing) do
    final_clusters =
      if preserve_existing do
        Map.merge(graph.clusters, new_clusters)
      else
        new_clusters
      end

    {:ok, %{graph | nodes: updated_nodes, clusters: final_clusters}}
  end

  defp finalize_clustered({:error, reason}, _graph, _preserve_existing), do: {:error, reason}

  defp ensure_dir_clusters(
         clusters_acc,
         existing_ids,
         total,
         segments,
         false,
         case_sensitive,
         budget
       ) do
    label = Enum.reduce(segments, "", &append_path(&2, &1))
    key = if case_sensitive, do: label, else: String.downcase(label)
    id = "dir:" <> key

    if Map.has_key?(clusters_acc, id) do
      {:ok, id, clusters_acc, total}
    else
      cluster = %Cluster{
        id: id,
        label: label,
        parent: nil,
        kind: :directory,
        meta: %{path: label}
      }

      with {:ok, updated, next_total} <-
             put_cluster_bounded(clusters_acc, existing_ids, total, cluster, budget) do
        {:ok, id, updated, next_total}
      end
    end
  end

  defp ensure_dir_clusters(
         clusters_acc,
         existing_ids,
         total,
         segments,
         true,
         case_sensitive,
         budget
       ) do
    depth = max(length(segments) - 1, 0)

    if depth > budget.max_depth do
      {:error, {:budget_exceeded, :max_depth, depth, budget.max_depth}}
    else
      init = {:ok, nil, clusters_acc, total, "", ""}

      Enum.reduce_while(segments, init, fn seg, {:ok, parent_id, acc, count, rel, norm} ->
        rel_path = append_path(rel, seg)
        norm_seg = if case_sensitive, do: seg, else: String.downcase(seg)
        norm_path = append_path(norm, norm_seg)
        id = "dir:" <> norm_path

        if Map.has_key?(acc, id) do
          {:cont, {:ok, id, acc, count, rel_path, norm_path}}
        else
          cluster = %Cluster{
            id: id,
            label: seg,
            parent: parent_id,
            kind: :directory,
            meta: %{path: rel_path}
          }

          case put_cluster_bounded(acc, existing_ids, count, cluster, budget) do
            {:ok, next_acc, next_count} ->
              {:cont, {:ok, id, next_acc, next_count, rel_path, norm_path}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end
      end)
      |> case do
        {:ok, last_id, updated, final_count, _rel, _norm} ->
          {:ok, last_id, updated, final_count}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp put_cluster_bounded(acc, existing_ids, total, %Cluster{} = cluster, budget) do
    %{id: id, label: label} = cluster

    cond do
      byte_size(id) > budget.max_id_bytes ->
        {:error, {:budget_exceeded, :max_id_bytes, byte_size(id), budget.max_id_bytes}}

      not Budget.valid_id?(id, budget.max_id_bytes) ->
        {:error, {:invalid_cluster_id, id}}

      byte_size(label) > budget.max_label_bytes ->
        {:error, {:budget_exceeded, :max_label_bytes, byte_size(label), budget.max_label_bytes}}

      MapSet.member?(existing_ids, id) ->
        {:ok, Map.put(acc, id, cluster), total}

      total >= budget.max_clusters ->
        {:error, {:budget_exceeded, :max_clusters, total + 1, budget.max_clusters}}

      true ->
        {:ok, Map.put(acc, id, cluster), total + 1}
    end
  end

  defp validate_path_input(path) do
    cond do
      byte_size(path) > @max_path_bytes ->
        {:error, {:budget_exceeded, :max_path_bytes, byte_size(path), @max_path_bytes}}

      not String.valid?(path) ->
        {:error, {:invalid_path, path}}

      true ->
        :ok
    end
  end

  defp extract_path(nil), do: {:ok, nil}

  defp extract_path(atom) when is_atom(atom) do
    atom |> Atom.to_string() |> extract_path()
  end

  defp extract_path(bin) when is_binary(bin) do
    cond do
      byte_size(bin) > @max_path_bytes ->
        {:error, {:budget_exceeded, :max_path_bytes, byte_size(bin), @max_path_bytes}}

      not String.valid?(bin) ->
        {:ok, nil}

      true ->
        trimmed = String.trim(bin)
        if trimmed == "", do: {:ok, nil}, else: {:ok, trimmed}
    end
  end

  defp extract_path(_other), do: {:ok, nil}

  defp extract_key(nil, _budget), do: {:ok, nil}

  defp extract_key(atom, budget) when is_atom(atom) do
    atom |> Atom.to_string() |> extract_key(budget)
  end

  defp extract_key(bin, budget) when is_binary(bin) do
    max_raw = max(@max_path_bytes, budget.max_id_bytes)

    cond do
      byte_size(bin) > max_raw ->
        {:error, {:budget_exceeded, :max_id_bytes, byte_size(bin), budget.max_id_bytes}}

      not String.valid?(bin) ->
        {:ok, nil}

      true ->
        trimmed = String.trim(bin)
        if trimmed == "", do: {:ok, nil}, else: {:ok, trimmed}
    end
  end

  defp extract_key(_other, _budget), do: {:ok, nil}

  # Iterative O(C) depth calculation safe against deep chains and cycles.
  defp compute_depths(clusters) do
    Enum.reduce(Map.keys(clusters), %{}, fn id, acc ->
      if Map.has_key?(acc, id) do
        acc
      else
        trace_depth(id, clusters, acc, MapSet.new(), [])
      end
    end)
  end

  defp trace_depth(curr, clusters, depths, seen, trail) do
    cond do
      Map.has_key?(depths, curr) ->
        assign_depths(trail, Map.fetch!(depths, curr), depths)

      MapSet.member?(seen, curr) ->
        assign_depths([curr | trail], -1, depths)

      true ->
        case Map.get(clusters, curr) do
          %Cluster{parent: parent_id} when is_binary(parent_id) ->
            if Map.has_key?(clusters, parent_id) do
              trace_depth(parent_id, clusters, depths, MapSet.put(seen, curr), [curr | trail])
            else
              assign_depths([curr | trail], -1, depths)
            end

          _root_or_missing ->
            assign_depths([curr | trail], -1, depths)
        end
    end
  end

  defp assign_depths(trail, base_depth, depths) do
    {updated, _last} =
      Enum.reduce(trail, {depths, base_depth}, fn cid, {dmap, prev_d} ->
        d = prev_d + 1
        {Map.put(dmap, cid, d), d}
      end)

    updated
  end

  defp validate_strategy(:app), do: :ok
  defp validate_strategy(:directory), do: :ok

  defp validate_strategy({:meta, key}) when is_atom(key) do
    if Budget.valid_id?(Atom.to_string(key), @max_kind_bytes) do
      :ok
    else
      {:error, {:invalid_cluster_strategy, {:meta, key}}}
    end
  end

  defp validate_strategy(fun) when is_function(fun, 1), do: :ok
  defp validate_strategy(other), do: {:error, {:invalid_cluster_strategy, other}}

  defp validate_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- validate_depth(Keyword.get(opts, :depth, :all)),
           :ok <- validate_bool(:nested, Keyword.get(opts, :nested, true)),
           :ok <- validate_bool(:case_sensitive, Keyword.get(opts, :case_sensitive, true)),
           :ok <- validate_bool(:is_directory, Keyword.get(opts, :is_directory, false)) do
        validate_bool(:preserve_existing, Keyword.get(opts, :preserve_existing, false))
      end
    else
      {:error, {:invalid_options, opts}}
    end
  end

  defp validate_opts(other), do: {:error, {:invalid_options, other}}

  defp validate_depth(:all), do: :ok
  defp validate_depth(n) when is_integer(n) and n > 0, do: :ok
  defp validate_depth(other), do: {:error, {:invalid_option, :depth, other}}

  defp validate_bool(_key, val) when is_boolean(val), do: :ok
  defp validate_bool(key, other), do: {:error, {:invalid_option, key, other}}
end
