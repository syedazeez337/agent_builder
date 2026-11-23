defmodule AB.Data.Schema.Policy do
  @moduledoc false

  alias AB.Data.JSON

  @dialect_https "https://json-schema.org/draft/2020-12/schema"
  @dialect_http "http://json-schema.org/draft/2020-12/schema"

  @cast_keywords ["jsv-cast", "x-jsv-cast"]
  @disallowed_keywords ["$vocabulary" | @cast_keywords]
  @unscanned_keywords ["const", "enum", "examples"]
  @schema_map_keywords [
    "properties",
    "patternProperties",
    "$defs",
    "definitions",
    "dependentSchemas"
  ]
  @schema_list_keywords ["allOf", "anyOf", "oneOf", "prefixItems"]
  @subschema_keywords [
    "additionalProperties",
    "items",
    "contains",
    "not",
    "if",
    "then",
    "else",
    "propertyNames",
    "unevaluatedProperties",
    "unevaluatedItems",
    "contentSchema"
  ]

  @default_max_schema_depth 64
  @default_max_schema_nodes 10_000
  @default_max_schema_bytes 1_048_576
  @default_max_refs 500
  @default_max_ref_depth 32

  @spec parse_limits(keyword()) :: {:ok, map()} | {:error, {:invalid_option, atom()}}
  def parse_limits(opts) do
    limits = %{
      max_schema_depth: Keyword.get(opts, :max_schema_depth, @default_max_schema_depth),
      max_schema_nodes: Keyword.get(opts, :max_schema_nodes, @default_max_schema_nodes),
      max_schema_bytes: Keyword.get(opts, :max_schema_bytes, @default_max_schema_bytes),
      max_refs: Keyword.get(opts, :max_refs, @default_max_refs),
      max_ref_depth: Keyword.get(opts, :max_ref_depth, @default_max_ref_depth)
    }

    case Enum.find(limits, fn {_k, v} -> not is_integer(v) or v < 1 end) do
      nil -> {:ok, limits}
      {key, _val} -> {:error, {:invalid_option, key}}
    end
  end

  @doc """
  Checks a root schema and its registry against the data-only policy.

  `def_pointers` lists every `$defs` and `definitions` entry at any depth as
  `{base, segments}`, where `base` is `:root` or the URI of the
  enclosing document, so the builder can compile unused definitions and reject
  broken references. Definitions inside a resource whose `$id` cannot be made
  absolute are not listed.

  `extra_meta_docs` lists legacy subschemas and reference targets outside
  standard schema keywords so they also pass the Draft 2020-12 meta-schema.
  """
  @spec prepare(term(), map(), map()) ::
          {:ok,
           %{
             root: boolean() | map(),
             registry: %{String.t() => map()},
             def_pointers: [{:root | String.t(), [String.t()]}],
             extra_meta_docs: [{String.t(), term()}]
           }}
          | {:error, term()}
  def prepare(raw_schema, registry, limits) do
    state = %{
      nodes: 0,
      refs: 0,
      ref_edges: %{},
      schema_edges: %{},
      anchors: %{},
      def_pointers: [],
      extra_meta_docs: [],
      visited: %{},
      pending_targets: [],
      target_nodes: %{},
      resources: %{},
      limits: limits
    }

    with :ok <- validate_root_shape(raw_schema),
         :ok <- validate_json_and_size(raw_schema, registry, limits),
         :ok <- scan_casts([raw_schema | Map.values(registry)]),
         state = index_documents(raw_schema, registry, state),
         {:ok, norm_root, state} <- walk_schema(raw_schema, new_ctx(:root, raw_schema), 0, state),
         {:ok, norm_reg, state} <- walk_registry(registry, state),
         {:ok, state} <- walk_reference_targets(state),
         :ok <- check_ref_depth(state) do
      {:ok,
       %{
         root: norm_root,
         registry: norm_reg,
         def_pointers: Enum.reverse(state.def_pointers),
         extra_meta_docs: Enum.reverse(state.extra_meta_docs)
       }}
    end
  end

  defp validate_root_shape(schema) when is_boolean(schema), do: :ok
  defp validate_root_shape(schema) when is_map(schema) and not is_struct(schema), do: :ok

  defp validate_root_shape(_other) do
    {:error, {:invalid_schema, "schema must be a boolean or JSON object"}}
  end

  defp validate_json_and_size(raw_schema, registry, limits) do
    val_opts = [max_depth: limits.max_schema_depth, max_nodes: limits.max_schema_nodes]

    with :ok <- validate_json_doc(raw_schema, val_opts),
         {:ok, root_bytes} <- encoded_size(raw_schema),
         {:ok, total_bytes} <- validate_registry_docs(registry, val_opts, root_bytes, limits) do
      if total_bytes > limits.max_schema_bytes do
        {:error, {:schema_too_large, total_bytes, limits.max_schema_bytes}}
      else
        :ok
      end
    end
  end

  defp validate_json_doc(doc, val_opts) do
    case JSON.validate_value(doc, val_opts) do
      :ok ->
        :ok

      {:error, {:max_depth_exceeded, _path, max}} ->
        {:error, {:schema_too_deep, max}}

      {:error, {:max_nodes_exceeded, max}} ->
        {:error, {:schema_too_complex, max}}

      {:error, {:invalid_key, _path}} ->
        {:error, {:invalid_schema, "schema keys must be strings"}}

      {:error, {:invalid_utf8, _path}} ->
        {:error, {:invalid_schema, "schema contains invalid UTF-8"}}

      {:error, {tag, _path, _detail}} ->
        {:error, {:invalid_schema, "schema must contain only JSON data (#{tag})"}}

      {:error, {tag, _path}} ->
        {:error, {:invalid_schema, "schema must contain only JSON data (#{tag})"}}
    end
  end

  defp validate_registry_docs(registry, val_opts, acc_bytes, limits) do
    Enum.reduce_while(registry, {:ok, acc_bytes}, fn {uri, doc}, {:ok, bytes} ->
      cond do
        disallowed_uri?(uri) ->
          {:halt, {:error, {:disallowed_uri, uri}}}

        not (is_map(doc) and not is_struct(doc)) ->
          {:halt, {:error, {:invalid_schema, "registry schema must be a JSON object"}}}

        true ->
          with :ok <- validate_json_doc(doc, val_opts),
               {:ok, doc_bytes} <- encoded_size(doc) do
            next_bytes = bytes + doc_bytes

            if next_bytes > limits.max_schema_bytes do
              {:halt, {:error, {:schema_too_large, next_bytes, limits.max_schema_bytes}}}
            else
              {:cont, {:ok, next_bytes}}
            end
          else
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  end

  defp encoded_size(doc) do
    case JSON.encode_to_iodata(doc) do
      {:ok, iodata} -> {:ok, IO.iodata_length(iodata)}
      {:error, _reason} -> {:error, {:invalid_schema, "schema is not JSON encodable"}}
    end
  end

  # A JSON pointer `$ref` can make JSV build any location as a schema,
  # including values under `const` or unknown keywords that the walk below
  # treats as data. JSV's cast vocabulary calls a BEAM module while building,
  # so every object anywhere in every document is checked for a cast spec.
  # A cast spec is a string or a list; an object or boolean under the same key
  # is a property schema, which the cast vocabulary cannot call.
  defp scan_casts(list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case scan_casts(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp scan_casts(map) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {key, value}, :ok ->
      if key in @cast_keywords and (is_binary(value) or is_list(value)) do
        {:halt, {:error, {:disallowed_keyword, key}}}
      else
        case scan_casts(value) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end
    end)
  end

  defp scan_casts(_scalar), do: :ok

  defp walk_registry(registry, state) do
    Enum.reduce_while(registry, {:ok, %{}, state}, fn {uri, doc}, {:ok, acc, st} ->
      case walk_schema(doc, new_ctx(uri, doc), 0, st) do
        {:ok, norm_doc, next_st} ->
          {:cont, {:ok, Map.put(acc, uri, norm_doc), next_st}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # A document and its physical path identify a schema regardless of URI aliases.
  defp new_ctx(doc, schema) do
    external = if doc == :root, do: :root, else: strip_fragment(doc)
    id = if is_map(schema), do: Map.get(schema, "$id")
    base = if is_binary(id) and strip_fragment(id) != "", do: strip_fragment(id), else: external

    %{
      doc: doc,
      path: [],
      base: base,
      namespaces: Enum.uniq([base, external]),
      parent: nil,
      eager?: true
    }
  end

  defp child(ctx, seg), do: %{ctx | path: [seg | ctx.path]}
  defp node_key(ctx), do: {ctx.doc, ctx.path}

  defp enter_resource(ctx, %{"$id" => id}) when ctx.path != [] and is_binary(id) do
    case strip_fragment(id) do
      "" ->
        ctx

      base_id ->
        case JSV.RNS.derive(ctx.base, base_id) do
          {:ok, base} -> %{ctx | base: base, namespaces: [base], eager?: true}
          {:error, _reason} -> %{ctx | eager?: false}
        end
    end
  rescue
    ArgumentError -> %{ctx | eager?: false}
  end

  defp enter_resource(ctx, _value), do: ctx

  defp index_documents(root, registry, state) do
    Enum.reduce([{:root, root} | Map.to_list(registry)], state, fn {doc, schema}, acc ->
      index_locations(schema, new_ctx(doc, schema), acc)
    end)
  end

  # Match JSV's discovery walk, which also looks for identifiers in annotations
  # and extensions. The map of names in a keyword like properties has no ID.
  defp index_locations(map, ctx, state) when is_map(map) do
    scoped = enter_resource(ctx, map)
    state = index_identifiers(map, ctx, scoped, state)

    Enum.reduce(map, state, fn
      {key, _value}, acc when key in @unscanned_keywords ->
        acc

      {key, value}, acc
      when is_map(value) and (key in @schema_map_keywords or key == "dependencies") ->
        key_ctx = child(scoped, key)

        Enum.reduce(value, acc, fn {name, sub}, st ->
          index_locations(sub, child(key_ctx, name), st)
        end)

      {key, value}, acc ->
        index_locations(value, child(scoped, key), acc)
    end)
  end

  defp index_locations(list, ctx, state) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce(state, fn {value, index}, acc ->
      index_locations(value, child(ctx, Integer.to_string(index)), acc)
    end)
  end

  defp index_locations(_scalar, _ctx, state), do: state

  defp index_identifiers(map, ctx, scoped, state) do
    resources =
      if ctx.path == [] or scoped.base != ctx.base do
        location = {ctx, scoped, map}

        Enum.reduce(scoped.namespaces, state.resources, fn ns, acc ->
          Map.update(acc, ns, [location], &[location | &1])
        end)
      else
        state.resources
      end

    names = [Map.get(map, "$anchor"), Map.get(map, "$dynamicAnchor"), id_anchor(map)]

    anchors =
      for ns <- scoped.namespaces,
          name <- Enum.uniq(names),
          is_binary(name),
          reduce: state.anchors do
        acc -> Map.update(acc, {ns, name}, [{ctx, map}], &[{ctx, map} | &1])
      end

    %{state | resources: resources, anchors: anchors}
  end

  defp id_anchor(%{"$id" => "#" <> name}) when name != "", do: name
  defp id_anchor(_map), do: nil

  defp walk_schema(schema, ctx, depth, state) do
    key = node_key(ctx)
    state = link_subschema(state, ctx.parent, key)

    case Map.fetch(state.visited, key) do
      {:ok, normalized} ->
        {:ok, normalized, state}

      :error ->
        with {:ok, state} <- bump_node(state, depth),
             {:ok, normalized, state} <-
               walk_schema_value(schema, enter_resource(ctx, schema), depth, state) do
          {:ok, normalized, %{state | visited: Map.put(state.visited, key, normalized)}}
        end
    end
  end

  defp link_subschema(state, nil, _key), do: state

  defp link_subschema(state, parent, key) do
    %{state | schema_edges: Map.update(state.schema_edges, parent, [key], &[key | &1])}
  end

  defp walk_schema_value(map, ctx, depth, state) when is_map(map) do
    with :ok <- check_disallowed_keywords(map),
         {:ok, map} <- check_and_normalize_dialect(map),
         :ok <- check_schema_uris(map),
         {:ok, state} <- record_refs(map, ctx, state) do
      walk_schema_entries(Map.to_list(map), ctx, depth + 1, %{}, state)
    end
  end

  defp walk_schema_value(other, _ctx, _depth, state), do: {:ok, other, state}

  defp walk_schema_entries([], _ctx, _depth, acc, state), do: {:ok, acc, state}

  defp walk_schema_entries([{key, value} | rest], ctx, depth, acc, state) do
    key_ctx = child(%{ctx | parent: node_key(ctx)}, key)

    result =
      cond do
        key in @schema_map_keywords and is_map(value) ->
          is_defs? = key in ["$defs", "definitions"]
          state = if is_defs?, do: collect_defs(key, value, key_ctx, state), else: state
          key_ctx = if is_defs?, do: %{key_ctx | parent: nil}, else: key_ctx
          walk_schema_map(Map.to_list(value), key_ctx, depth, %{}, state)

        key in @schema_list_keywords and is_list(value) ->
          walk_schema_list(value, 0, key_ctx, depth, [], state)

        key in @subschema_keywords ->
          walk_schema(value, key_ctx, depth, state)

        key == "dependencies" and is_map(value) ->
          walk_dependencies(Map.to_list(value), key_ctx, depth, %{}, state)

        true ->
          {:ok, value, state}
      end

    case result do
      {:ok, norm_value, next_state} ->
        walk_schema_entries(rest, ctx, depth, Map.put(acc, key, norm_value), next_state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp collect_defs(key, defs, ctx, state) do
    pointers =
      for name <- Map.keys(defs), ctx.eager? do
        {ctx.doc, Enum.reverse([name | ctx.path])}
      end

    extra_meta =
      if key == "definitions" do
        Enum.reduce(defs, state.extra_meta_docs, fn {name, sub}, acc ->
          [{target_label(child(ctx, name)), sub} | acc]
        end)
      else
        state.extra_meta_docs
      end

    %{
      state
      | def_pointers: Enum.reverse(pointers, state.def_pointers),
        extra_meta_docs: extra_meta
    }
  end

  defp walk_schema_map([], _ctx, _depth, acc, state), do: {:ok, acc, state}

  defp walk_schema_map([{name, sub} | rest], ctx, depth, acc, state) do
    case walk_schema(sub, child(ctx, name), depth, state) do
      {:ok, norm_sub, next_state} ->
        walk_schema_map(rest, ctx, depth, Map.put(acc, name, norm_sub), next_state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp walk_schema_list([], _idx, _ctx, _depth, acc, state) do
    {:ok, Enum.reverse(acc), state}
  end

  defp walk_schema_list([item | rest], idx, ctx, depth, acc, state) do
    case walk_schema(item, child(ctx, Integer.to_string(idx)), depth, state) do
      {:ok, norm_item, next_state} ->
        walk_schema_list(rest, idx + 1, ctx, depth, [norm_item | acc], next_state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp walk_dependencies([], _ctx, _depth, acc, state), do: {:ok, acc, state}

  defp walk_dependencies([{name, val} | rest], ctx, depth, acc, state)
       when is_map(val) or is_boolean(val) do
    sub_ctx = child(ctx, name)

    case walk_schema(val, sub_ctx, depth, state) do
      {:ok, norm_val, next_state} ->
        next_state = add_meta_doc(next_state, sub_ctx, norm_val)
        walk_dependencies(rest, ctx, depth, Map.put(acc, name, norm_val), next_state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp walk_dependencies([{name, val} | rest], ctx, depth, acc, state) do
    walk_dependencies(rest, ctx, depth, Map.put(acc, name, val), state)
  end

  defp walk_reference_targets(%{pending_targets: []} = state), do: {:ok, state}

  defp walk_reference_targets(state) do
    pending = state.pending_targets
    state = %{state | pending_targets: []}

    Enum.reduce_while(pending, {:ok, state}, fn ref, {:ok, st} ->
      case visit_reference_target(ref, st) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, next} -> walk_reference_targets(next)
      error -> error
    end
  end

  defp visit_reference_target(ref, state) do
    if Map.has_key?(state.target_nodes, ref) do
      {:ok, state}
    else
      targets = locate_targets(ref, state)
      keys = Enum.map(targets, fn {ctx, _schema} -> node_key(ctx) end)
      keys = if keys == [], do: [{:unresolved, ref}], else: keys
      state = %{state | target_nodes: Map.put(state.target_nodes, ref, keys)}

      Enum.reduce_while(targets, {:ok, state}, fn {ctx, schema}, {:ok, st} ->
        if Map.has_key?(st.visited, node_key(ctx)) do
          {:cont, {:ok, st}}
        else
          case walk_schema(schema, ctx, 0, st) do
            {:ok, normalized, next} -> {:cont, {:ok, add_meta_doc(next, ctx, normalized)}}
            {:error, _reason} = error -> {:halt, error}
          end
        end
      end)
    end
  end

  defp locate_targets(%JSV.Ref{ns: ns, kind: :anchor, arg: name}, state) do
    Map.get(state.anchors, {ns, name}, [])
  end

  defp locate_targets(%JSV.Ref{ns: ns, kind: :top}, state) do
    for {ctx, _scoped, schema} <- Map.get(state.resources, ns, []), do: {ctx, schema}
  end

  defp locate_targets(%JSV.Ref{ns: ns, kind: :pointer, arg: segments}, state) do
    for {_ctx, scoped, doc} <- Map.get(state.resources, ns, []),
        {:ok, ctx, schema} <- [resolve_pointer(doc, scoped, segments)] do
      {ctx, schema}
    end
  end

  defp locate_targets({:unparsed, _ref}, _state), do: []

  defp resolve_pointer(value, ctx, [segment | rest]) do
    with {:ok, canonical, child_value} <- step_pointer(value, segment) do
      child_ctx = child(ctx, canonical)

      case rest do
        [] -> {:ok, child_ctx, child_value}
        _ -> resolve_pointer(child_value, enter_resource(child_ctx, child_value), rest)
      end
    end
  end

  defp step_pointer(map, segment) when is_map(map) do
    with {:ok, value} <- Map.fetch(map, segment), do: {:ok, segment, value}
  end

  defp step_pointer(list, segment) when is_list(list) do
    case Integer.parse(segment) do
      {index, ""} when index >= 0 ->
        with {:ok, value} <- Enum.fetch(list, index), do: {:ok, Integer.to_string(index), value}

      _other ->
        :error
    end
  end

  defp step_pointer(_other, _segment), do: :error

  defp add_meta_doc(state, ctx, schema) do
    %{state | extra_meta_docs: [{target_label(ctx), schema} | state.extra_meta_docs]}
  end

  defp target_label(%{doc: :root, path: path}), do: format_fragment_pointer(path)
  defp target_label(%{doc: doc, path: path}), do: doc <> format_fragment_pointer(path)

  defp bump_node(state, depth) do
    next_nodes = state.nodes + 1

    cond do
      depth > state.limits.max_schema_depth ->
        {:error, {:schema_too_deep, state.limits.max_schema_depth}}

      next_nodes > state.limits.max_schema_nodes ->
        {:error, {:schema_too_complex, state.limits.max_schema_nodes}}

      true ->
        {:ok, %{state | nodes: next_nodes}}
    end
  end

  defp check_disallowed_keywords(map) do
    case Enum.find(@disallowed_keywords, &Map.has_key?(map, &1)) do
      nil -> :ok
      keyword -> {:error, {:disallowed_keyword, keyword}}
    end
  end

  defp check_and_normalize_dialect(%{"$schema" => @dialect_https} = map), do: {:ok, map}

  defp check_and_normalize_dialect(%{"$schema" => @dialect_http} = map) do
    {:ok, Map.put(map, "$schema", @dialect_https)}
  end

  defp check_and_normalize_dialect(%{"$schema" => uri}) when is_binary(uri) do
    {:error, {:unsupported_dialect, uri}}
  end

  defp check_and_normalize_dialect(%{"$schema" => _other}) do
    {:error, {:invalid_schema, "$schema must be a string"}}
  end

  defp check_and_normalize_dialect(map), do: {:ok, map}

  defp check_schema_uris(map) do
    Enum.reduce_while(["$id", "$ref", "$dynamicRef"], :ok, fn key, :ok ->
      case Map.fetch(map, key) do
        {:ok, uri} when is_binary(uri) ->
          if disallowed_uri?(uri) do
            {:halt, {:error, {:disallowed_uri, uri}}}
          else
            {:cont, :ok}
          end

        _other ->
          {:cont, :ok}
      end
    end)
  end

  defp disallowed_uri?(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme} when is_binary(scheme) -> String.downcase(scheme) == "jsv"
      _other -> false
    end
  end

  defp record_refs(map, ctx, state) do
    refs_here =
      for key <- ["$ref", "$dynamicRef"],
          ref = Map.get(map, key),
          is_binary(ref),
          do: ref

    next_count = state.refs + length(refs_here)

    cond do
      next_count > state.limits.max_refs ->
        {:error, {:max_refs_exceeded, state.limits.max_refs}}

      refs_here == [] ->
        {:ok, state}

      true ->
        targets = refs_here |> Enum.map(&parse_ref(&1, ctx.base)) |> Enum.uniq()

        {:ok,
         %{
           state
           | refs: next_count,
             ref_edges: Map.put(state.ref_edges, node_key(ctx), targets),
             pending_targets: Enum.reverse(targets, state.pending_targets)
         }}
    end
  end

  defp parse_ref(ref, base) do
    case JSV.Ref.parse(ref, base) do
      {:ok, parsed} -> parsed
      {:error, _reason} -> {:unparsed, ref}
    end
  rescue
    ArgumentError -> {:unparsed, ref}
  end

  defp check_ref_depth(%{ref_edges: refs}) when map_size(refs) == 0, do: :ok

  defp check_ref_depth(state) do
    graph = :digraph.new([:private])

    try do
      Enum.each(state.schema_edges, fn {source, targets} ->
        Enum.each(targets, &add_edge(graph, source, &1, 0))
      end)

      Enum.each(state.ref_edges, fn {source, refs} ->
        targets = Enum.flat_map(refs, &Map.fetch!(state.target_nodes, &1))
        Enum.each(targets, &add_edge(graph, source, &1, 1))
      end)

      {membership, sizes} = component_membership(graph)
      {edges, internal_sources} = component_edges(graph, membership)

      # Recursive schemas are legal. A simple path through a recursive component
      # can use at most one outgoing reference per source and size - 1 edges.
      weights =
        Map.new(sizes, fn {component, size} ->
          sources = Map.get(internal_sources, component, MapSet.new())
          {component, min(size - 1, MapSet.size(sources))}
        end)

      check_component_depth(edges, weights, state.limits.max_ref_depth)
    after
      :digraph.delete(graph)
    end
  end

  defp add_edge(graph, source, target, weight) do
    :digraph.add_vertex(graph, source)
    :digraph.add_vertex(graph, target)
    :digraph.add_edge(graph, source, target, weight)
  end

  defp component_membership(graph) do
    graph
    |> :digraph_utils.strong_components()
    |> Enum.with_index()
    |> Enum.reduce({%{}, %{}}, fn {nodes, component}, {membership, sizes} ->
      membership = Enum.reduce(nodes, membership, &Map.put(&2, &1, component))
      {membership, Map.put(sizes, component, length(nodes))}
    end)
  end

  defp component_edges(graph, membership) do
    Enum.reduce(:digraph.edges(graph), {%{}, %{}}, fn edge, {edges, internal} ->
      {^edge, source, target, weight} = :digraph.edge(graph, edge)
      from = Map.fetch!(membership, source)
      to = Map.fetch!(membership, target)

      cond do
        from != to ->
          {Map.update(edges, from, [{to, weight}], &[{to, weight} | &1]), internal}

        weight == 1 and source != target ->
          {edges, Map.update(internal, from, MapSet.new([source]), &MapSet.put(&1, source))}

        true ->
          {edges, internal}
      end
    end)
  end

  defp check_component_depth(edges, weights, max_depth) do
    Enum.reduce_while(weights, %{}, fn {component, _weight}, memo ->
      {depth, memo} = longest_chain(component, edges, weights, memo)

      if depth > max_depth do
        {:halt, {:error, {:max_ref_depth_exceeded, max_depth}}}
      else
        {:cont, memo}
      end
    end)
    |> case do
      {:error, _reason} = error -> error
      _memo -> :ok
    end
  end

  defp longest_chain(component, edges, weights, memo) do
    case Map.fetch(memo, component) do
      {:ok, depth} ->
        {depth, memo}

      :error ->
        {tail_depth, memo} =
          Enum.reduce(Map.get(edges, component, []), {0, memo}, fn {target, weight},
                                                                   {best, acc} ->
            {depth, next} = longest_chain(target, edges, weights, acc)
            {max(best, weight + depth), next}
          end)

        depth = Map.fetch!(weights, component) + tail_depth
        {depth, Map.put(memo, component, depth)}
    end
  end

  defp strip_fragment(uri) do
    uri |> String.split("#", parts: 2) |> hd()
  end

  defp format_fragment_pointer([]), do: "#"

  defp format_fragment_pointer(rev_segments) do
    escaped =
      rev_segments
      |> Enum.reverse()
      |> Enum.map_join("", fn seg ->
        "/" <> (seg |> String.replace("~", "~0") |> String.replace("/", "~1"))
      end)

    "#" <> escaped
  end
end
