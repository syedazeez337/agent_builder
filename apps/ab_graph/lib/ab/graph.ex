defmodule AB.Graph do
  @moduledoc """
  Pure-Elixir graph representation, clustering, layout dispatch and SVG export.

  `AB.Graph` is the public entry point for rung 22. It holds validated nodes,
  edges and clusters, lays them out deterministically using layered (Sugiyama),
  tidy tree, force-directed or squarified treemap engines, and renders SVG 2
  for modern browsers and embedded web views.

  For explorer callers executing large or untrusted layouts, prefer
  `AB.Graph.Runner` so work runs under bounded concurrency, a deadline and a
  per-task heap limit.
  """

  alias AB.Graph.Budget
  alias AB.Graph.Cluster
  alias AB.Graph.Clustering
  alias AB.Graph.Edge
  alias AB.Graph.Layout
  alias AB.Graph.Layout.Result
  alias AB.Graph.Node
  alias AB.Graph.SVG

  defstruct nodes: %{}, edges: %{}, clusters: %{}, meta: %{}

  # A struct whose collections are maps; entry contents are checked by validate/2.
  # Structs are maps but not enumerable, so collections must be plain maps.
  defguardp is_plain_map(m) when is_map(m) and not is_map_key(m, :__struct__)

  defguardp is_graph(g)
            when is_struct(g, __MODULE__) and is_plain_map(:erlang.map_get(:nodes, g)) and
                   is_plain_map(:erlang.map_get(:edges, g)) and
                   is_plain_map(:erlang.map_get(:clusters, g))

  @typedoc "A graph identifier."
  @type id :: String.t()

  @typedoc "An immutable graph of nodes, edges and clusters."
  @type t :: %__MODULE__{
          nodes: %{optional(id()) => Node.t()},
          edges: %{optional(id()) => Edge.t()},
          clusters: %{optional(id()) => Cluster.t()},
          meta: map()
        }

  @doc "Creates an empty graph with optional metadata."
  @spec new(map()) :: t() | {:error, {:invalid_meta, term()}}
  def new(meta \\ %{})
  def new(meta) when is_map(meta), do: %__MODULE__{meta: meta}
  def new(other), do: {:error, {:invalid_meta, other}}

  @doc """
  Builds and validates a graph from a spec map or keyword list.

  Supported keys:

    * `:nodes` - list of `AB.Graph.Node` structs, `{id, attrs}` tuples, ids or maps
    * `:edges` - list of `AB.Graph.Edge` structs, `{source, target}`,
      `{source, target, attrs}` tuples or maps
    * `:clusters` - list of `AB.Graph.Cluster` structs, `{id, attrs}` tuples, ids or maps
    * `:meta` - graph-level metadata map

  Unlabeled parallel edges (edges supplied without an explicit `:id`) are sorted
  canonically before deterministic `#2`, `#3` suffixes are assigned, so reordering
  the input edge list produces identical edge IDs.
  """
  @spec from_spec(map() | keyword(), keyword()) :: {:ok, t()} | {:error, term()}
  def from_spec(spec, opts \\ [])

  def from_spec(spec, opts) when is_list(spec) and is_list(opts) do
    if Keyword.keyword?(spec) do
      spec |> Map.new() |> from_spec(opts)
    else
      {:error, {:invalid_spec, spec}}
    end
  end

  def from_spec(spec, opts) when is_plain_map(spec) and is_list(opts) do
    meta = Map.get(spec, :meta, %{})
    raw_clusters = Map.get(spec, :clusters, [])
    raw_nodes = Map.get(spec, :nodes, [])
    raw_edges = Map.get(spec, :edges, [])

    with {:ok, budget} <- Budget.from_opts(opts),
         :ok <- validate_meta(meta),
         :ok <-
           check_list_budget(
             :max_clusters,
             raw_clusters,
             budget.max_clusters,
             :invalid_clusters_spec
           ),
         :ok <- check_list_budget(:max_nodes, raw_nodes, budget.max_nodes, :invalid_nodes_spec),
         :ok <- check_list_budget(:max_edges, raw_edges, budget.max_edges, :invalid_edges_spec),
         {:ok, graph} <- add_spec_clusters(new(meta), raw_clusters),
         {:ok, graph} <- add_spec_nodes(graph, raw_nodes),
         {:ok, graph} <- add_spec_edges(graph, raw_edges),
         :ok <- validate(graph, budget: budget) do
      {:ok, graph}
    end
  end

  def from_spec(spec, opts) when (is_list(spec) or is_plain_map(spec)) and not is_list(opts) do
    {:error, {:invalid_options, opts}}
  end

  def from_spec(other, _opts), do: {:error, {:invalid_spec, other}}

  @doc "Adds a node struct or node id to `graph`, failing on duplicate ids."
  @spec add_node(t(), Node.t() | id()) :: {:ok, t()} | {:error, term()}
  def add_node(graph, node) when is_graph(graph) and is_struct(node, Node) do
    with :ok <- Node.validate(node) do
      if Map.has_key?(graph.nodes, node.id) do
        {:error, {:duplicate_node, node.id}}
      else
        {:ok, %{graph | nodes: Map.put(graph.nodes, node.id, node)}}
      end
    end
  end

  def add_node(graph, id) when is_graph(graph), do: add_node(graph, id, [])
  def add_node(other, _node), do: {:error, {:invalid_graph, other}}

  @doc "Builds and adds a node by `id` and `attrs`, failing on duplicate ids."
  @spec add_node(t(), id(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def add_node(graph, id, attrs) when is_graph(graph) do
    with {:ok, node} <- Node.new(id, attrs) do
      add_node(graph, node)
    end
  end

  def add_node(other, _id, _attrs), do: {:error, {:invalid_graph, other}}

  @doc "Inserts or replaces a node struct or node id in `graph`."
  @spec put_node(t(), Node.t() | id()) :: {:ok, t()} | {:error, term()}
  def put_node(graph, node) when is_graph(graph) and is_struct(node, Node) do
    with :ok <- Node.validate(node) do
      {:ok, %{graph | nodes: Map.put(graph.nodes, node.id, node)}}
    end
  end

  def put_node(graph, id) when is_graph(graph), do: put_node(graph, id, [])
  def put_node(other, _node), do: {:error, {:invalid_graph, other}}

  @doc "Builds and inserts or replaces a node by `id` and `attrs`."
  @spec put_node(t(), id(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def put_node(graph, id, attrs) when is_graph(graph) do
    with {:ok, node} <- Node.new(id, attrs) do
      put_node(graph, node)
    end
  end

  def put_node(other, _id, _attrs), do: {:error, {:invalid_graph, other}}

  @doc "Removes a node and all incident edges from `graph`."
  @spec remove_node(t(), id()) :: t() | {:error, term()}
  def remove_node(graph, id) when is_graph(graph) and is_binary(id) do
    edges = Map.reject(graph.edges, fn {_eid, edge} -> touches?(edge, id) end)
    %{graph | nodes: Map.delete(graph.nodes, id), edges: edges}
  end

  def remove_node(graph, id), do: {:error, {:invalid_argument, :remove_node, {graph, id}}}

  defp touches?(%Edge{source: source, target: target}, id), do: source == id or target == id
  defp touches?(_other, _id), do: false

  @doc "Adds a validated `AB.Graph.Edge` struct to `graph`, failing on duplicate ids."
  @spec add_edge(t(), Edge.t()) :: {:ok, t()} | {:error, term()}
  def add_edge(graph, edge) when is_graph(graph) and is_struct(edge, Edge) do
    with :ok <- Edge.validate(edge) do
      if Map.has_key?(graph.edges, edge.id) do
        {:error, {:duplicate_edge, edge.id}}
      else
        {:ok, %{graph | edges: Map.put(graph.edges, edge.id, edge)}}
      end
    end
  end

  def add_edge(graph, edge), do: {:error, {:invalid_argument, :add_edge, {graph, edge}}}

  @doc """
  Builds and adds an edge between `source` and `target`.

  When `:id` is omitted and parallel edges share endpoints, a deterministic
  suffix (`#2`, `#3`, ...) is assigned in call order. Callers requiring
  order-independent incremental inserts across parallel edges should pass
  explicit `:id` values or use `from_spec/2`.
  """
  @spec add_edge(t(), id(), id(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def add_edge(graph, source, target, attrs \\ [])

  def add_edge(graph, source, target, attrs) when is_graph(graph) do
    with {:ok, map} <- normalize_attrs(attrs) do
      case Map.get(map, :id) do
        nil ->
          auto_id = next_edge_id(graph.edges, source, target)

          with {:ok, edge} <- Edge.new(source, target, Map.put(map, :id, auto_id)) do
            add_edge(graph, edge)
          end

        _explicit ->
          with {:ok, edge} <- Edge.new(source, target, map) do
            add_edge(graph, edge)
          end
      end
    end
  end

  def add_edge(other, _source, _target, _attrs), do: {:error, {:invalid_graph, other}}

  @doc "Removes an edge by id from `graph`."
  @spec remove_edge(t(), id()) :: t() | {:error, term()}
  def remove_edge(graph, edge_id) when is_graph(graph) and is_binary(edge_id) do
    %{graph | edges: Map.delete(graph.edges, edge_id)}
  end

  def remove_edge(graph, id), do: {:error, {:invalid_argument, :remove_edge, {graph, id}}}

  @doc "Adds a cluster struct or cluster id to `graph`, failing on duplicate ids."
  @spec add_cluster(t(), Cluster.t() | id()) :: {:ok, t()} | {:error, term()}
  def add_cluster(graph, cluster) when is_graph(graph) and is_struct(cluster, Cluster) do
    with :ok <- Cluster.validate(cluster) do
      if Map.has_key?(graph.clusters, cluster.id) do
        {:error, {:duplicate_cluster, cluster.id}}
      else
        {:ok, %{graph | clusters: Map.put(graph.clusters, cluster.id, cluster)}}
      end
    end
  end

  def add_cluster(graph, id) when is_graph(graph), do: add_cluster(graph, id, [])
  def add_cluster(other, _cluster), do: {:error, {:invalid_graph, other}}

  @doc "Builds and adds a cluster by `id` and `attrs`, failing on duplicate ids."
  @spec add_cluster(t(), id(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def add_cluster(graph, id, attrs) when is_graph(graph) do
    with {:ok, cluster} <- Cluster.new(id, attrs) do
      add_cluster(graph, cluster)
    end
  end

  def add_cluster(other, _id, _attrs), do: {:error, {:invalid_graph, other}}

  @doc "Removes a cluster and clears references to it from nodes and child clusters."
  @spec remove_cluster(t(), id()) :: t() | {:error, term()}
  def remove_cluster(graph, cluster_id) when is_graph(graph) and is_binary(cluster_id) do
    nodes =
      Map.new(graph.nodes, fn
        {id, %Node{cluster: ^cluster_id} = node} -> {id, %{node | cluster: nil}}
        entry -> entry
      end)

    clusters =
      graph.clusters
      |> Map.delete(cluster_id)
      |> Map.new(fn
        {id, %Cluster{parent: ^cluster_id} = cluster} -> {id, %{cluster | parent: nil}}
        entry -> entry
      end)

    %{graph | nodes: nodes, clusters: clusters}
  end

  def remove_cluster(graph, id), do: {:error, {:invalid_argument, :remove_cluster, {graph, id}}}

  @doc "Fetches a node by id, returning `{:ok, node}` or `:error`."
  @spec get_node(t(), id()) :: {:ok, Node.t()} | :error | {:error, term()}
  def get_node(graph, id) when is_graph(graph) and is_binary(id), do: Map.fetch(graph.nodes, id)
  def get_node(graph, id), do: {:error, {:invalid_argument, :get_node, {graph, id}}}

  @doc "Fetches an edge by id, returning `{:ok, edge}` or `:error`."
  @spec get_edge(t(), id()) :: {:ok, Edge.t()} | :error | {:error, term()}
  def get_edge(graph, id) when is_graph(graph) and is_binary(id), do: Map.fetch(graph.edges, id)
  def get_edge(graph, id), do: {:error, {:invalid_argument, :get_edge, {graph, id}}}

  @doc "Fetches a cluster by id, returning `{:ok, cluster}` or `:error`."
  @spec get_cluster(t(), id()) :: {:ok, Cluster.t()} | :error | {:error, term()}
  def get_cluster(graph, id) when is_graph(graph) and is_binary(id) do
    Map.fetch(graph.clusters, id)
  end

  def get_cluster(graph, id), do: {:error, {:invalid_argument, :get_cluster, {graph, id}}}

  @doc "Returns all nodes sorted deterministically by id."
  @spec nodes(t()) :: [Node.t()] | {:error, term()}
  def nodes(graph) when is_graph(graph), do: sorted_values(graph.nodes)
  def nodes(other), do: {:error, {:invalid_graph, other}}

  @doc "Returns all edges sorted deterministically by id."
  @spec edges(t()) :: [Edge.t()] | {:error, term()}
  def edges(graph) when is_graph(graph), do: sorted_values(graph.edges)
  def edges(other), do: {:error, {:invalid_graph, other}}

  @doc "Returns all clusters sorted deterministically by id."
  @spec clusters(t()) :: [Cluster.t()] | {:error, term()}
  def clusters(graph) when is_graph(graph), do: sorted_values(graph.clusters)
  def clusters(other), do: {:error, {:invalid_graph, other}}

  # Sorting by the map key equals sorting by id for validated graphs and never
  # dereferences a possibly malformed entry.
  defp sorted_values(map) do
    map |> Enum.sort_by(fn {key, _value} -> key end) |> Enum.map(fn {_key, value} -> value end)
  end

  @doc "Returns all outgoing edges from `node_id` sorted by id."
  @spec out_edges(t(), id()) :: [Edge.t()] | {:error, term()}
  def out_edges(graph, node_id) when is_graph(graph) and is_binary(node_id) do
    graph |> edges() |> Enum.filter(&match?(%Edge{source: ^node_id}, &1))
  end

  def out_edges(graph, id), do: {:error, {:invalid_argument, :out_edges, {graph, id}}}

  @doc "Returns all incoming edges to `node_id` sorted by id."
  @spec in_edges(t(), id()) :: [Edge.t()] | {:error, term()}
  def in_edges(graph, node_id) when is_graph(graph) and is_binary(node_id) do
    graph |> edges() |> Enum.filter(&match?(%Edge{target: ^node_id}, &1))
  end

  def in_edges(graph, id), do: {:error, {:invalid_argument, :in_edges, {graph, id}}}

  @doc """
  Returns sorted neighbor node ids for `node_id` in the given direction
  (`:both`, `:out` or `:in`).
  """
  @spec neighbors(t(), id(), :both | :out | :in) :: [id()] | {:error, term()}
  def neighbors(graph, node_id, direction \\ :both)

  def neighbors(graph, node_id, direction)
      when is_graph(graph) and is_binary(node_id) and direction in [:both, :out, :in] do
    all = edges(graph)

    out_ids =
      if direction in [:both, :out] do
        for %Edge{source: ^node_id, target: t} <- all, t != node_id, do: t
      else
        []
      end

    in_ids =
      if direction in [:both, :in] do
        for %Edge{target: ^node_id, source: s} <- all, s != node_id, do: s
      else
        []
      end

    (out_ids ++ in_ids) |> Enum.uniq() |> Enum.sort()
  end

  def neighbors(graph, id, direction),
    do: {:error, {:invalid_argument, :neighbors, {graph, id, direction}}}

  @doc """
  Validates graph shape, key-to-id integrity, budgets, references and cluster hierarchy.

  Every map entry is checked before any sorting or arithmetic takes place, so
  manually constructed malformed structs return `{:error, reason}` instead of raising.
  Cluster parent cycles return `{:error, {:cluster_cycle, cycle}}` where `cycle`
  follows child-to-parent order, is rotated to start at the lexicographically
  smallest cluster id in the cycle, and repeats that starting id at the end.
  """
  @spec validate(t(), keyword()) :: :ok | {:error, term()}
  def validate(graph, opts \\ [])

  def validate(%__MODULE__{} = graph, opts) when is_list(opts) do
    with {:ok, budget} <- Budget.from_opts(opts),
         :ok <- validate_graph_maps(graph),
         :ok <- Budget.check_limit(:max_nodes, map_size(graph.nodes), budget.max_nodes),
         :ok <- Budget.check_limit(:max_edges, map_size(graph.edges), budget.max_edges),
         :ok <- Budget.check_limit(:max_clusters, map_size(graph.clusters), budget.max_clusters),
         :ok <- validate_node_entries(graph.nodes, budget),
         :ok <- validate_cluster_entries(graph.clusters, budget),
         :ok <- validate_edge_entries(graph.edges, graph.nodes, budget),
         :ok <- validate_node_clusters(graph.nodes, graph.clusters) do
      validate_cluster_hierarchy(graph.clusters, budget.max_depth)
    end
  end

  def validate(%__MODULE__{}, opts), do: {:error, {:invalid_options, opts}}
  def validate(other, _opts), do: {:error, {:invalid_graph, other}}

  @doc "Groups nodes into clusters using `AB.Graph.Clustering.cluster_by/3`."
  @spec cluster_by(t(), Clustering.strategy(), keyword()) :: {:ok, t()} | {:error, term()}
  def cluster_by(graph, strategy, opts \\ []), do: Clustering.cluster_by(graph, strategy, opts)

  @doc "Runs a layout engine on `graph` via `AB.Graph.Layout.run/3`."
  @spec layout(t(), Layout.engine(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def layout(graph, engine, opts \\ []), do: Layout.run(graph, engine, opts)

  @doc "Renders a laid-out `AB.Graph.Layout.Result` to deterministic SVG."
  @spec to_svg(Result.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def to_svg(result, svg_opts \\ []), do: SVG.render(result, svg_opts)

  @doc """
  Lays out `graph` with `engine` and renders the result to deterministic SVG.

  Pass `:layout_opts` and `:svg_opts` inside `opts`, or pass layout options
  directly alongside SVG keys (`:theme`, `:title`, `:id_prefix`, `:class`,
  `:font_family`, `:font_size`, `:show_edge_labels`, `:show_cluster_labels`,
  `:show_arrows`, `:heatmap`, `:max_svg_bytes`).
  """
  @spec render_svg(t(), Layout.engine(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def render_svg(graph, engine, opts \\ [])

  def render_svg(graph, engine, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {layout_opts, svg_opts} = split_render_opts(opts)

      with {:ok, result} <- layout(graph, engine, layout_opts) do
        SVG.render(result, svg_opts)
      end
    else
      {:error, {:invalid_options, opts}}
    end
  end

  def render_svg(_graph, _engine, opts), do: {:error, {:invalid_options, opts}}

  defp split_render_opts(opts) do
    if Keyword.has_key?(opts, :layout_opts) or Keyword.has_key?(opts, :svg_opts) do
      {Keyword.get(opts, :layout_opts, []), Keyword.get(opts, :svg_opts, [])}
    else
      svg_keys = [
        :theme,
        :title,
        :id_prefix,
        :class,
        :font_family,
        :font_size,
        :show_edge_labels,
        :show_cluster_labels,
        :show_arrows,
        :heatmap,
        :max_svg_bytes
      ]

      {svg_opts, layout_opts} = Keyword.split(opts, svg_keys)

      shared_keys = [
        :budget,
        :max_label_bytes,
        :max_id_bytes,
        :max_depth,
        :max_nodes,
        :max_edges,
        :max_clusters
      ]

      svg_opts =
        Enum.reduce(shared_keys, svg_opts, fn key, acc ->
          case Keyword.fetch(layout_opts, key) do
            {:ok, value} -> Keyword.put_new(acc, key, value)
            :error -> acc
          end
        end)

      {layout_opts, svg_opts}
    end
  end

  defp check_list_budget(metric, list, limit, invalid) do
    Budget.check_limit(metric, length(list), limit)
  rescue
    ArgumentError -> {:error, {invalid, list}}
  end

  defp add_spec_clusters(graph, list) when is_list(list) do
    Enum.reduce_while(list, {:ok, graph}, fn
      %Cluster{} = cluster, {:ok, acc} ->
        cont_or_halt(add_cluster(acc, cluster))

      {id, attrs}, {:ok, acc} ->
        cont_or_halt(add_cluster(acc, id, attrs))

      %{id: id} = map, {:ok, acc} ->
        cont_or_halt(add_cluster(acc, id, Map.delete(map, :id)))

      id, {:ok, acc} when is_binary(id) ->
        cont_or_halt(add_cluster(acc, id, []))

      other, {:ok, _acc} ->
        {:halt, {:error, {:invalid_cluster_spec, other}}}
    end)
  end

  defp add_spec_clusters(_graph, other), do: {:error, {:invalid_clusters_spec, other}}

  defp add_spec_nodes(graph, list) when is_list(list) do
    Enum.reduce_while(list, {:ok, graph}, fn
      %Node{} = node, {:ok, acc} ->
        cont_or_halt(add_node(acc, node))

      {id, attrs}, {:ok, acc} ->
        cont_or_halt(add_node(acc, id, attrs))

      %{id: id} = map, {:ok, acc} ->
        cont_or_halt(add_node(acc, id, Map.delete(map, :id)))

      id, {:ok, acc} when is_binary(id) ->
        cont_or_halt(add_node(acc, id, []))

      other, {:ok, _acc} ->
        {:halt, {:error, {:invalid_node_spec, other}}}
    end)
  end

  defp add_spec_nodes(_graph, other), do: {:error, {:invalid_nodes_spec, other}}

  # Separate explicit-id edges from auto-id edges so unlabeled parallel edges get
  # order-independent deterministic IDs in O(E log E) time.
  defp add_spec_edges(graph, list) when is_list(list) do
    with {:ok, explicit, auto} <- partition_spec_edges(list),
         {:ok, g1} <- insert_explicit_edges(graph, explicit) do
      insert_auto_edges(g1, auto)
    end
  end

  defp add_spec_edges(_graph, other), do: {:error, {:invalid_edges_spec, other}}

  defp partition_spec_edges(list) do
    Enum.reduce_while(list, {:ok, [], []}, fn item, {:ok, exp, auto} ->
      case parse_edge_spec(item) do
        {:ok, {:explicit, edge}} -> {:cont, {:ok, [edge | exp], auto}}
        {:ok, {:auto, spec}} -> {:cont, {:ok, exp, [spec | auto]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, exp, auto} -> {:ok, Enum.reverse(exp), auto}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_edge_spec(%Edge{} = edge) do
    with :ok <- Edge.validate(edge), do: {:ok, {:explicit, edge}}
  end

  defp parse_edge_spec({source, target}), do: parse_edge_attrs(source, target, %{})
  defp parse_edge_spec({source, target, attrs}), do: parse_edge_attrs(source, target, attrs)

  defp parse_edge_spec(%{source: source, target: target} = map) do
    parse_edge_attrs(source, target, Map.drop(map, [:source, :target]))
  end

  defp parse_edge_spec(other), do: {:error, {:invalid_edge_spec, other}}

  defp parse_edge_attrs(source, target, attrs) do
    with {:ok, map} <- normalize_attrs(attrs) do
      case Map.get(map, :id) do
        nil ->
          with {:ok, edge} <- Edge.new(source, target, map) do
            {:ok, {:auto, edge}}
          end

        _id ->
          with {:ok, edge} <- Edge.new(source, target, map) do
            {:ok, {:explicit, edge}}
          end
      end
    end
  end

  defp insert_explicit_edges(graph, edges) do
    Enum.reduce_while(edges, {:ok, graph}, fn edge, {:ok, acc} ->
      cont_or_halt(add_edge(acc, edge))
    end)
  end

  defp insert_auto_edges(graph, auto_edges) do
    sorted = Enum.sort_by(auto_edges, &canonical_edge_sort_key/1, &edge_key_before?/2)

    Enum.reduce_while(sorted, {:ok, graph, %{}}, fn edge, {:ok, acc, counters} ->
      pair = {edge.source, edge.target}
      start_n = Map.get(counters, pair, 1)
      {id, next_n} = allocate_counter_edge_id(acc.edges, edge.source, edge.target, start_n)
      named = %{edge | id: id}

      case add_edge(acc, named) do
        {:ok, next_graph} -> {:cont, {:ok, next_graph, Map.put(counters, pair, next_n)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, final_graph, _counters} -> {:ok, final_graph}
      {:error, reason} -> {:error, reason}
    end
  end

  defp canonical_edge_sort_key(%Edge{} = e) do
    kind_key =
      case e.kind do
        nil -> ""
        a when is_atom(a) -> Atom.to_string(a)
        b when is_binary(b) -> b
      end

    {e.source, e.target, e.label || "", kind_key, e.weight, e.directed, e.label, e.kind, e.meta}
  end

  # Ordinary term ordering treats some distinct numbers as equal. Resolve
  # those ties without serializing metadata for the usual distinct edge keys.
  defp edge_key_before?(left, right) when left == right and left !== right do
    :erlang.term_to_binary(left, [:deterministic]) <=
      :erlang.term_to_binary(right, [:deterministic])
  end

  defp edge_key_before?(left, right), do: left <= right

  defp allocate_counter_edge_id(edges, source, target, 1) do
    base = "#{source}->#{target}"

    if Map.has_key?(edges, base) do
      allocate_counter_edge_id(edges, source, target, 2)
    else
      {base, 2}
    end
  end

  defp allocate_counter_edge_id(edges, source, target, n) do
    candidate = "#{source}->#{target}##{n}"

    if Map.has_key?(edges, candidate) do
      allocate_counter_edge_id(edges, source, target, n + 1)
    else
      {candidate, n + 1}
    end
  end

  defp cont_or_halt({:ok, acc}), do: {:cont, {:ok, acc}}
  defp cont_or_halt({:error, reason}), do: {:halt, {:error, reason}}

  # Exponential + binary probe finds the next free suffix in O(log k) map lookups.
  defp next_edge_id(edges, source, target) when is_binary(source) and is_binary(target) do
    base = "#{source}->#{target}"

    if Map.has_key?(edges, base) do
      high = find_upper_bound(edges, base, 2)
      low = max(div(high, 2), 2)
      free_n = binary_search_free(edges, base, low, high)
      "#{base}##{free_n}"
    else
      base
    end
  end

  defp next_edge_id(_edges, _source, _target), do: ""

  defp find_upper_bound(edges, base, n) do
    if Map.has_key?(edges, "#{base}##{n}") do
      find_upper_bound(edges, base, n * 2)
    else
      n
    end
  end

  defp binary_search_free(_edges, _base, low, high) when low >= high, do: low

  defp binary_search_free(edges, base, low, high) do
    mid = div(low + high, 2)

    if Map.has_key?(edges, "#{base}##{mid}") do
      binary_search_free(edges, base, mid + 1, high)
    else
      binary_search_free(edges, base, low, mid)
    end
  end

  defp normalize_attrs(attrs) when is_map(attrs), do: {:ok, attrs}

  defp normalize_attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      {:ok, Map.new(attrs)}
    else
      {:error, {:invalid_attrs, attrs}}
    end
  end

  defp normalize_attrs(other), do: {:error, {:invalid_attrs, other}}

  defp validate_meta(meta) when is_map(meta), do: :ok
  defp validate_meta(other), do: {:error, {:invalid_meta, other}}

  defp validate_graph_maps(graph) do
    cond do
      not plain_map?(graph.nodes) ->
        {:error, {:invalid_graph_field, :nodes, graph.nodes}}

      not plain_map?(graph.edges) ->
        {:error, {:invalid_graph_field, :edges, graph.edges}}

      not plain_map?(graph.clusters) ->
        {:error, {:invalid_graph_field, :clusters, graph.clusters}}

      not is_map(graph.meta) ->
        {:error, {:invalid_graph_field, :meta, graph.meta}}

      true ->
        :ok
    end
  end

  defp plain_map?(m), do: is_plain_map(m)

  defp validate_node_entries(nodes_map, budget) do
    Enum.reduce_while(nodes_map, :ok, fn
      {key, %Node{} = node}, :ok ->
        with :ok <- Node.validate(node, budget),
             :ok <- check_key_match(:mismatched_node_key, key, node.id) do
          {:cont, :ok}
        else
          {:error, {:mismatched_node_key, _, _} = reason} -> {:halt, {:error, reason}}
          {:error, reason} -> {:halt, {:error, {:invalid_node, node.id, reason}}}
        end

      {key, other}, :ok ->
        {:halt, {:error, {:invalid_node_entry, key, other}}}
    end)
  end

  defp validate_cluster_entries(clusters_map, budget) do
    Enum.reduce_while(clusters_map, :ok, fn
      {key, %Cluster{} = cluster}, :ok ->
        with :ok <- Cluster.validate(cluster, budget),
             :ok <- check_key_match(:mismatched_cluster_key, key, cluster.id) do
          {:cont, :ok}
        else
          {:error, {:mismatched_cluster_key, _, _} = reason} -> {:halt, {:error, reason}}
          {:error, reason} -> {:halt, {:error, {:invalid_cluster, cluster.id, reason}}}
        end

      {key, other}, :ok ->
        {:halt, {:error, {:invalid_cluster_entry, key, other}}}
    end)
  end

  defp validate_edge_entries(edges_map, nodes_map, budget) do
    Enum.reduce_while(edges_map, :ok, fn
      {key, %Edge{} = edge}, :ok ->
        with :ok <- Edge.validate(edge, budget),
             :ok <- check_key_match(:mismatched_edge_key, key, edge.id),
             :ok <- ensure_endpoint(nodes_map, edge.source),
             :ok <- ensure_endpoint(nodes_map, edge.target) do
          {:cont, :ok}
        else
          {:error, {:mismatched_edge_key, _, _} = reason} -> {:halt, {:error, reason}}
          {:missing, endpoint} -> {:halt, {:error, {:unknown_edge_endpoint, edge.id, endpoint}}}
          {:error, reason} -> {:halt, {:error, {:invalid_edge, edge.id, reason}}}
        end

      {key, other}, :ok ->
        {:halt, {:error, {:invalid_edge_entry, key, other}}}
    end)
  end

  defp check_key_match(_tag, key, id) when key == id, do: :ok
  defp check_key_match(tag, key, id), do: {:error, {tag, key, id}}

  defp ensure_endpoint(nodes_map, endpoint) do
    if Map.has_key?(nodes_map, endpoint), do: :ok, else: {:missing, endpoint}
  end

  defp validate_node_clusters(nodes_map, clusters_map) do
    Enum.reduce_while(nodes_map, :ok, fn {_key, node}, :ok ->
      if is_nil(node.cluster) or Map.has_key?(clusters_map, node.cluster) do
        {:cont, :ok}
      else
        {:halt, {:error, {:unknown_cluster, node.id, node.cluster}}}
      end
    end)
  end

  # Memoized O(C) iterative traversal checks missing parents, cycles and max_depth.
  defp validate_cluster_hierarchy(clusters, max_depth) do
    ids = clusters |> Map.keys() |> Enum.sort()

    Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, depths} ->
      if Map.has_key?(depths, id) do
        {:cont, {:ok, depths}}
      else
        case walk_cluster_chain(id, clusters, depths, MapSet.new(), [], max_depth) do
          {:ok, next_depths} -> {:cont, {:ok, next_depths}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
    |> case do
      {:ok, _depths} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp walk_cluster_chain(curr, clusters, depths, active_set, trail, max_depth) do
    cond do
      Map.has_key?(depths, curr) ->
        base = Map.fetch!(depths, curr)
        record_chain_depths(trail, base, depths, max_depth)

      MapSet.member?(active_set, curr) ->
        cycle = extract_cycle(curr, trail)
        {:error, {:cluster_cycle, cycle}}

      true ->
        case Map.fetch!(clusters, curr).parent do
          nil ->
            record_chain_depths([curr | trail], -1, depths, max_depth)

          parent_id ->
            if Map.has_key?(clusters, parent_id) do
              walk_cluster_chain(
                parent_id,
                clusters,
                depths,
                MapSet.put(active_set, curr),
                [curr | trail],
                max_depth
              )
            else
              {:error, {:unknown_parent_cluster, curr, parent_id}}
            end
        end
    end
  end

  defp record_chain_depths(trail, base_depth, depths, max_depth) do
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

  # Extracts the cycle from child-to-parent `trail`, rotates it to start at the
  # lexicographically smallest cluster id, and closes it by repeating that id.
  defp extract_cycle(target, trail) do
    segment = Enum.take_while(trail, fn id -> id != target end)
    cycle_nodes = [target | Enum.reverse(segment)]
    min_id = Enum.min(cycle_nodes)
    {before, from_min} = Enum.split_while(cycle_nodes, fn id -> id != min_id end)
    from_min ++ before ++ [min_id]
  end
end
