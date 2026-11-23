defmodule AB.Graph.Layout.Result do
  @moduledoc """
  The deterministic output produced by an `AB.Graph.Layout` engine.

  `validate/2` is the single contract between layout producers and the SVG
  renderer: `AB.Graph.Layout.run/3` applies it to every engine's output, and
  `AB.Graph.SVG.render/2` applies it to every input, so a successful layout
  always renders (subject only to the output byte budget).
  """

  alias AB.Graph.Budget
  alias AB.Graph.Geometry
  alias AB.Graph.Layout.PositionedCluster
  alias AB.Graph.Layout.PositionedNode
  alias AB.Graph.Layout.RoutedEdge
  alias AB.Graph.Node

  @enforce_keys [:layout, :width, :height]
  defstruct [
    :layout,
    :width,
    :height,
    nodes: [],
    edges: [],
    clusters: [],
    meta: %{}
  ]

  @typedoc "A complete laid-out graph ready for SVG rendering or inspection."
  @type t :: %__MODULE__{
          layout: atom(),
          width: float(),
          height: float(),
          nodes: [PositionedNode.t()],
          edges: [RoutedEdge.t()],
          clusters: [PositionedCluster.t()],
          meta: map()
        }

  @max_kind_bytes 128
  @max_translate 1.0e12

  defguardp is_shiftable(v) when is_number(v) and v >= -@max_translate and v <= @max_translate

  @doc "Returns a map from node id to `AB.Graph.Layout.PositionedNode`."
  @spec node_map(t()) :: %{String.t() => PositionedNode.t()} | {:error, term()}
  def node_map(%__MODULE__{nodes: nodes}) when is_list(nodes) do
    if Enum.all?(nodes, &match?(%PositionedNode{id: id} when is_binary(id), &1)) do
      Map.new(nodes, fn node -> {node.id, node} end)
    else
      {:error, {:invalid_result, :nodes, nodes}}
    end
  end

  def node_map(other), do: {:error, {:invalid_result, :result, other}}

  @doc "Returns a map from cluster id to `AB.Graph.Layout.PositionedCluster`."
  @spec cluster_map(t()) :: %{String.t() => PositionedCluster.t()} | {:error, term()}
  def cluster_map(%__MODULE__{clusters: clusters}) when is_list(clusters) do
    if Enum.all?(clusters, &match?(%PositionedCluster{id: id} when is_binary(id), &1)) do
      Map.new(clusters, fn cluster -> {cluster.id, cluster} end)
    else
      {:error, {:invalid_result, :clusters, clusters}}
    end
  end

  def cluster_map(other), do: {:error, {:invalid_result, :result, other}}

  @doc """
  Validates every field the SVG renderer consumes.

  Checks the layout name, canvas extents (`AB.Graph.Budget.max_canvas/0`),
  element counts, identifiers, labels (against `budget.max_label_bytes`), kinds, cluster
  references, metadata maps, node subtitles, heat, links, path data, label
  positions and edge flags. Out-of-range coordinates return
  `{:error, {:budget_exceeded, :max_canvas, value, limit}}`; malformed fields
  return `{:error, {:invalid_result, field, value}}` or a field-specific reason.
  """
  @spec validate(t(), Budget.t()) :: :ok | {:error, term()}
  def validate(result, budget \\ Budget.default())

  def validate(%__MODULE__{} = result, %Budget{} = budget) do
    with :ok <- validate_layout_name(result.layout),
         :ok <- Budget.check_canvas(result.width, 0, {:invalid_result, :width, result.width}),
         :ok <- Budget.check_canvas(result.height, 0, {:invalid_result, :height, result.height}),
         :ok <- check(is_map(result.meta), {:invalid_result, :meta, result.meta}),
         :ok <- check_count(result.clusters, :clusters, :max_clusters, budget.max_clusters),
         :ok <- check_count(result.nodes, :nodes, :max_nodes, budget.max_nodes),
         :ok <- check_count(result.edges, :edges, :max_edges, budget.max_edges),
         :ok <- validate_list(result.clusters, &validate_cluster(&1, budget)),
         :ok <- validate_list(result.nodes, &validate_node(&1, budget)) do
      validate_list(result.edges, &validate_edge(&1, budget))
    end
  end

  def validate(%__MODULE__{}, other), do: {:error, {:invalid_option, :budget, other}}
  def validate(other, _budget), do: {:error, {:invalid_result, :result, other}}

  @doc """
  Translates every node, edge and cluster by `{dx, dy}`.

  Returns `{:error, reason}` for non-numeric offsets, malformed results or path
  data that is not made of absolute `M`/`L`/`Q`/`C` commands and number pairs.
  """
  @spec translate(t(), number(), number()) :: {:ok, t()} | {:error, term()}
  def translate(%__MODULE__{nodes: nodes, edges: edges, clusters: clusters} = result, dx, dy)
      when is_number(dx) and is_number(dy) and is_list(nodes) and is_list(edges) and
             is_list(clusters) do
    err = {:invalid_argument, :translate, {result, dx, dy}}

    with {:ok, fdx} <- Budget.bounded_float(dx, -@max_translate, @max_translate, err),
         {:ok, fdy} <- Budget.bounded_float(dy, -@max_translate, @max_translate, err),
         {:ok, shifted_nodes} <- translate_nodes(nodes, fdx, fdy),
         {:ok, shifted_clusters} <- translate_clusters(clusters, fdx, fdy),
         {:ok, shifted_edges} <- translate_edges(edges, fdx, fdy) do
      {:ok, %{result | nodes: shifted_nodes, edges: shifted_edges, clusters: shifted_clusters}}
    end
  end

  def translate(result, dx, dy), do: {:error, {:invalid_argument, :translate, {result, dx, dy}}}

  defp translate_nodes(nodes, dx, dy) do
    Enum.reduce_while(nodes, {:ok, []}, fn
      %PositionedNode{x: x, y: y} = node, {:ok, acc} when is_shiftable(x) and is_shiftable(y) ->
        {:cont, {:ok, [%{node | x: x + dx, y: y + dy} | acc]}}

      bad, {:ok, _acc} ->
        {:halt, {:error, {:invalid_result, :node, bad}}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp translate_clusters(clusters, dx, dy) do
    Enum.reduce_while(clusters, {:ok, []}, fn
      %PositionedCluster{x: x, y: y} = c, {:ok, acc} when is_shiftable(x) and is_shiftable(y) ->
        {:cont, {:ok, [%{c | x: x + dx, y: y + dy} | acc]}}

      bad, {:ok, _acc} ->
        {:halt, {:error, {:invalid_result, :cluster, bad}}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp translate_edges(edges, dx, dy) do
    Enum.reduce_while(edges, {:ok, []}, fn
      %RoutedEdge{points: points} = edge, {:ok, acc} when is_list(points) ->
        with {:ok, shifted_pts} <- shift_points(points, dx, dy),
             {:ok, shifted_label_pos} <- shift_point(edge.label_pos, dx, dy),
             {:ok, shifted_d} <- shift_path_d(edge.path_d, dx, dy) do
          shifted = %{
            edge
            | points: shifted_pts,
              path_d: shifted_d,
              label_pos: shifted_label_pos
          }

          {:cont, {:ok, [shifted | acc]}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end

      bad, {:ok, _acc} ->
        {:halt, {:error, {:invalid_result, :edge, bad}}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp shift_points(points, dx, dy) do
    Enum.reduce_while(points, {:ok, []}, fn
      {px, py}, {:ok, acc} when is_shiftable(px) and is_shiftable(py) ->
        {:cont, {:ok, [{px + dx, py + dy} | acc]}}

      bad, {:ok, _acc} ->
        {:halt, {:error, {:invalid_result, :points, bad}}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp shift_point({lx, ly}, dx, dy) when is_shiftable(lx) and is_shiftable(ly) do
    {:ok, {lx + dx, ly + dy}}
  end

  defp shift_point(nil, _dx, _dy), do: {:ok, nil}
  defp shift_point(bad, _dx, _dy), do: {:error, {:invalid_result, :label_pos, bad}}

  # Translates absolute M/L/Q/C path commands emitted by AB.Graph.Routing.
  defp shift_path_d("", _dx, _dy), do: {:ok, ""}

  defp shift_path_d(path_d, dx, dy) when is_binary(path_d) do
    tokens = String.split(path_d, " ", trim: true)

    case shift_tokens(tokens, dx, dy, []) do
      {:ok, rev} -> {:ok, rev |> Enum.reverse() |> Enum.join(" ")}
      :error -> {:error, {:invalid_result, :path_d, path_d}}
    end
  end

  defp shift_path_d(other, _dx, _dy), do: {:error, {:invalid_result, :path_d, other}}

  defp shift_tokens([], _dx, _dy, acc), do: {:ok, acc}

  defp shift_tokens([cmd | rest], dx, dy, acc) when cmd in ["M", "L", "Q", "C"] do
    shift_tokens(rest, dx, dy, [cmd | acc])
  end

  defp shift_tokens([x_str, y_str | rest], dx, dy, acc) do
    with {x, ""} <- Float.parse(x_str),
         {y, ""} <- Float.parse(y_str),
         nx when is_binary(nx) <- Geometry.format_number(x + dx),
         ny when is_binary(ny) <- Geometry.format_number(y + dy) do
      shift_tokens(rest, dx, dy, [ny, nx | acc])
    else
      _other -> :error
    end
  end

  defp shift_tokens([_dangling], _dx, _dy, _acc), do: :error

  ## Validation

  defp validate_layout_name(atom) when is_atom(atom) do
    if Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, Atom.to_string(atom)),
      do: :ok,
      else: {:error, {:invalid_result, :layout, atom}}
  end

  defp validate_layout_name(other), do: {:error, {:invalid_result, :layout, other}}

  defp check_count(list, field, metric, limit) do
    Budget.check_limit(metric, length(list), limit)
  rescue
    ArgumentError -> {:error, {:invalid_result, field, list}}
  end

  defp validate_list(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_cluster(%PositionedCluster{} = c, budget) do
    valid_depth? = is_integer(c.depth) and c.depth >= 0 and c.depth <= budget.max_depth

    with :ok <- check(Budget.valid_id?(c.id, budget.max_id_bytes), {:invalid_cluster_id, c.id}),
         :ok <- check(valid_depth?, {:invalid_result, :depth, c.depth}),
         :ok <- validate_label(c.label, budget),
         :ok <- validate_kind(c.kind),
         :ok <- validate_opt_id(c.parent, :parent, budget),
         :ok <- check(is_map(c.meta), {:invalid_result, :meta, c.meta}) do
      validate_rect(c.x, c.y, c.width, c.height)
    end
  end

  defp validate_cluster(other, _budget), do: {:error, {:invalid_result, :cluster, other}}

  defp validate_node(%PositionedNode{} = n, budget) do
    with :ok <- check(Budget.valid_id?(n.id, budget.max_id_bytes), {:invalid_node_id, n.id}),
         :ok <- validate_label(n.label, budget),
         :ok <- validate_kind(n.kind),
         :ok <- validate_opt_id(n.cluster, :cluster, budget),
         :ok <- validate_rect(n.x, n.y, n.width, n.height),
         :ok <- validate_heat(n.id, n.heat),
         :ok <- validate_href(n.id, n.href),
         :ok <- check(is_map(n.meta), {:invalid_result, :meta, n.meta}) do
      validate_subtitle(Map.get(n.meta, :subtitle), budget)
    end
  end

  defp validate_node(other, _budget), do: {:error, {:invalid_result, :node, other}}

  defp validate_edge(%RoutedEdge{} = e, budget) do
    max_id = budget.max_id_bytes

    with :ok <- check(Budget.valid_id?(e.id, max_id), {:invalid_edge_id, e.id}),
         :ok <- check(Budget.valid_id?(e.source, max_id), {:invalid_endpoint, :source, e.source}),
         :ok <- check(Budget.valid_id?(e.target, max_id), {:invalid_endpoint, :target, e.target}),
         :ok <- check(valid_path_d?(e.path_d), {:invalid_result, :path_d, e.path_d}),
         :ok <- validate_opt_label(e.label, budget),
         :ok <- validate_opt_point(e.label_pos),
         :ok <- validate_kind(e.kind),
         :ok <- check(is_boolean(e.directed), {:invalid_result, :directed, e.directed}),
         :ok <- check(is_boolean(e.reversed), {:invalid_result, :reversed, e.reversed}) do
      check(is_map(e.meta), {:invalid_result, :meta, e.meta})
    end
  end

  defp validate_edge(other, _budget), do: {:error, {:invalid_result, :edge, other}}

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, reason}

  defp validate_rect(x, y, w, h) do
    with :ok <- Budget.check_canvas(x, -Budget.max_canvas(), {:invalid_result, :x, x}),
         :ok <- Budget.check_canvas(y, -Budget.max_canvas(), {:invalid_result, :y, y}),
         :ok <- Budget.check_canvas(w, 0, {:invalid_result, :width, w}) do
      Budget.check_canvas(h, 0, {:invalid_result, :height, h})
    end
  end

  # Labels are normalized and escaped at render time; here they only need to be
  # bounded UTF-8 strings.
  defp validate_label(label, budget) when is_binary(label) do
    cond do
      not String.valid?(label) ->
        {:error, {:invalid_label, label}}

      byte_size(label) > budget.max_label_bytes ->
        {:error, {:budget_exceeded, :max_label_bytes, byte_size(label), budget.max_label_bytes}}

      true ->
        :ok
    end
  end

  defp validate_label(other, _budget), do: {:error, {:invalid_label, other}}

  defp validate_opt_label(nil, _budget), do: :ok
  defp validate_opt_label(label, budget), do: validate_label(label, budget)

  defp validate_subtitle(nil, _budget), do: :ok
  defp validate_subtitle(sub, budget), do: validate_label(sub, budget)

  defp validate_kind(nil), do: :ok

  defp validate_kind(kind) when is_atom(kind) do
    validate_kind_string(Atom.to_string(kind), kind)
  end

  defp validate_kind(kind) when is_binary(kind), do: validate_kind_string(kind, kind)
  defp validate_kind(other), do: {:error, {:invalid_kind, other}}

  defp validate_kind_string(str, original) do
    if Budget.valid_id?(str, @max_kind_bytes), do: :ok, else: {:error, {:invalid_kind, original}}
  end

  defp validate_opt_id(nil, _field, _budget), do: :ok

  defp validate_opt_id(id, field, budget) do
    if Budget.valid_id?(id, budget.max_id_bytes),
      do: :ok,
      else: {:error, {:invalid_result, field, id}}
  end

  defp validate_heat(_id, nil), do: :ok

  defp validate_heat(id, heat) do
    case Budget.bounded_float(heat, 0, 1.0, {:invalid_result, {:heat, id}, heat}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp validate_href(_id, nil), do: :ok

  defp validate_href(id, href) do
    case Node.validate_href(href) do
      {:ok, _} -> :ok
      {:error, {:unsafe_href, bad}} -> {:error, {:unsafe_href, id, bad}}
    end
  end

  # Validate the absolute command subset emitted by Routing. Each command needs
  # a complete parameter group, and repeat groups use the same command arity.
  defp valid_path_d?(""), do: true

  defp valid_path_d?(d) when is_binary(d) do
    case :binary.split(d, " ", [:global, :trim_all]) do
      ["M" | rest] -> path_groups?(rest, 2)
      _ -> false
    end
  end

  defp valid_path_d?(_other), do: false

  defp path_groups?(tokens, arity) do
    case take_path_group(tokens, arity) do
      {:ok, []} -> true
      {:ok, ["M" | rest]} -> path_groups?(rest, 2)
      {:ok, ["L" | rest]} -> path_groups?(rest, 2)
      {:ok, ["Q" | rest]} -> path_groups?(rest, 4)
      {:ok, ["C" | rest]} -> path_groups?(rest, 6)
      {:ok, rest} -> path_groups?(rest, arity)
      :error -> false
    end
  end

  defp take_path_group(rest, 0), do: {:ok, rest}

  defp take_path_group([token | rest], count) do
    if Regex.match?(~r/\A-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)\z/, token) do
      take_path_group(rest, count - 1)
    else
      :error
    end
  end

  defp take_path_group([], _count), do: :error

  defp validate_opt_point(nil), do: :ok

  defp validate_opt_point({x, y} = pt) do
    err = {:invalid_result, :label_pos, pt}
    max_c = Budget.max_canvas()

    with :ok <- Budget.check_canvas(x, -max_c, err) do
      Budget.check_canvas(y, -max_c, err)
    end
  end

  defp validate_opt_point(other), do: {:error, {:invalid_result, :label_pos, other}}
end
