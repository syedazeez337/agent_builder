defmodule AB.Index do
  @moduledoc """
  BEAM-native code index for repositories (Rung 20).

  Ingests Elixir and Erlang source files in parallel under `AB.Index.TaskSupervisor`,
  builds ETS read models (`read_concurrency: true`), a BM25 full-text index,
  call and module dependency graphs with `:digraph_utils` SCC collapse, and
  supports incremental refresh (from explicit changes or `git diff`) and
  schema-versioned persistence via `AB.Data.BlobStore`.
  """

  alias AB.Index.{BM25, Component, Edge, Graph, Ingest, Persistence}
  alias AB.Index.Parser.Elixir, as: ElixirParser
  alias AB.Index.Parser.Erlang, as: ErlangParser
  alias AB.Platform.Executable
  alias AB.Platform.Path, as: PlatformPath

  @max_worker_heap_words 8_000_000
  @parse_timeout_ms 10_000

  @type t :: %__MODULE__{
          root: String.t(),
          ets: :ets.table(),
          files: %{String.t() => map()},
          components: %{String.t() => Component.t()},
          graph: Graph.resolved(),
          bm25: BM25.t(),
          external_edges: [Edge.t()],
          external_components: %{String.t() => Component.t()},
          opts: keyword()
        }

  defstruct [
    :root,
    :ets,
    files: %{},
    components: %{},
    graph: %{
      call_edges: [],
      module_edges: [],
      callees_by_caller: %{},
      callers_by_callee: %{},
      dynamic_callers_by_module: %{},
      sccs: []
    },
    bm25: %BM25{},
    external_edges: [],
    external_components: %{},
    opts: []
  ]

  @type change ::
          %{kind: :renamed, from: String.t(), to: String.t()}
          | %{kind: :added | :modified | :deleted, path: String.t()}

  @doc """
  Builds a fresh code index for `root`.

  ## Options
  * `:persist_dir` - optional directory (inside `root`) to persist the snapshot.
  * `:exclude_dirs` - extra directory names to skip.
  * `:respect_gitignore` - whether to honor `.gitignore` (default `true`).
  * `:max_concurrency` - bounded parser concurrency (default `min(schedulers, 16)`).
  """
  @spec build(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def build(root, opts \\ []) when is_binary(root) and is_list(opts) do
    started = System.monotonic_time()

    result =
      with {:ok, norm_root} <- PlatformPath.normalize(root),
           {:ok, file_entries} <- Ingest.list_files(norm_root, opts) do
        parsed_files = parse_files_parallel(file_entries, opts)
        index = assemble_index(norm_root, parsed_files, %{}, [], opts)

        if persist_dir = Keyword.get(opts, :persist_dir) do
          _ = Persistence.save(persist_dir, snapshot_from_index(index))
        end

        {:ok, index}
      end

    emit_telemetry(:build, started, result, %{root: root})
    result
  end

  @doc """
  Incrementally refreshes `index` for a list of file changes (`:added`, `:modified`,
  `:deleted`, `:renamed`) so the result matches a full rebuild.
  """
  @spec refresh(t(), [change()]) :: {:ok, t()} | {:error, term()}
  def refresh(%__MODULE__{} = index, changes) when is_list(changes) do
    started = System.monotonic_time()

    updated_files =
      Enum.reduce(changes, index.files, fn change, files_acc ->
        apply_change(index.root, change, files_acc, index.opts)
      end)

    close(index)

    next =
      assemble_index(
        index.root,
        updated_files,
        index.external_components,
        index.external_edges,
        index.opts
      )

    if persist_dir = Keyword.get(index.opts, :persist_dir) do
      _ = Persistence.save(persist_dir, snapshot_from_index(next))
    end

    emit_telemetry(:refresh, started, {:ok, next}, %{changes: length(changes)})
    {:ok, next}
  end

  @doc """
  Refreshes `index` using `git diff --name-status` against `base_ref` (default `"HEAD"`).
  """
  @spec refresh_from_git(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def refresh_from_git(%__MODULE__{} = index, base_ref \\ "HEAD") when is_binary(base_ref) do
    case git_changes(index.root, base_ref) do
      {:ok, changes} -> refresh(index, changes)
      {:error, _} = err -> err
    end
  end

  @doc """
  Merges external components and edges (for example from Rung 26 LSP plugins)
  into the index, preserving source provenance and confidence.
  """
  @spec merge_external(t(), [Component.t()], [Edge.t()]) :: {:ok, t()}
  def merge_external(%__MODULE__{} = index, ext_components, ext_edges)
      when is_list(ext_components) and is_list(ext_edges) do
    merged_ext_comps =
      Enum.reduce(ext_components, index.external_components, fn %Component{} = c, acc ->
        Map.put(acc, c.id, c)
      end)

    merged_ext_edges = Enum.uniq(index.external_edges ++ ext_edges)
    close(index)

    next =
      assemble_index(
        index.root,
        index.files,
        merged_ext_comps,
        merged_ext_edges,
        index.opts
      )

    {:ok, next}
  end

  @doc "Releases the ETS table owned by `index`. Safe and idempotent from any process."
  @spec close(t()) :: :ok
  def close(%__MODULE__{ets: ets}) do
    if ets != nil and :ets.info(ets) != :undefined do
      try do
        :ets.delete(ets)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Looks up a component by canonical ID via ETS."
  @spec get_component(t(), String.t()) :: {:ok, Component.t()} | :error
  def get_component(%__MODULE__{ets: ets, components: components}, id) when is_binary(id) do
    case ets_lookup(ets, {:component, id}) do
      {:ok, comp} -> {:ok, comp}
      :error -> Map.fetch(components, id)
    end
  end

  @doc "Returns all indexed components, optionally filtered by `:app`, `:kind`, `:path`, `:callable_only`."
  @spec list_components(t(), keyword()) :: [Component.t()]
  def list_components(%__MODULE__{components: components}, filters \\ []) do
    app = Keyword.get(filters, :app)
    kind = Keyword.get(filters, :kind)
    path_prefix = Keyword.get(filters, :path)
    callable_only = Keyword.get(filters, :callable_only, false)

    components
    |> Map.values()
    |> Enum.filter(fn comp ->
      (is_nil(app) or comp.app == app) and
        (is_nil(kind) or comp.kind == kind) and
        (is_nil(path_prefix) or String.starts_with?(comp.path, path_prefix)) and
        (not callable_only or comp.callable?)
    end)
    |> Enum.sort_by(&{&1.path, &1.start_line, &1.id})
  end

  @doc "Returns all indexed relative file paths sorted deterministically."
  @spec list_files(t()) :: [String.t()]
  def list_files(%__MODULE__{files: files}) do
    files |> Map.keys() |> Enum.sort()
  end

  @doc "Returns direct callees of `symbol_id` defined in the repository."
  @spec callees(t(), String.t()) :: [String.t()]
  def callees(%__MODULE__{ets: ets, graph: graph}, symbol_id) when is_binary(symbol_id) do
    case ets_lookup(ets, {:callees, symbol_id}) do
      {:ok, list} -> list
      :error -> Map.get(graph.callees_by_caller, symbol_id, [])
    end
  end

  @doc "Returns direct callers of `symbol_id` defined in the repository."
  @spec callers(t(), String.t()) :: [String.t()]
  def callers(%__MODULE__{ets: ets, graph: graph}, symbol_id) when is_binary(symbol_id) do
    case ets_lookup(ets, {:callers, symbol_id}) do
      {:ok, list} -> list
      :error -> Map.get(graph.callers_by_callee, symbol_id, [])
    end
  end

  @doc "Returns callable symbols in `module_name` that perform unresolved dynamic calls."
  @spec dynamic_callers(t(), String.t()) :: [String.t()]
  def dynamic_callers(%__MODULE__{graph: graph}, module_name) when is_binary(module_name) do
    Map.get(graph.dynamic_callers_by_module, module_name, [])
  end

  @doc "Returns transitive callers impacted by changes to `symbol_id`."
  @spec impact(t(), String.t(), pos_integer()) :: [String.t()]
  def impact(%__MODULE__{graph: graph}, symbol_id, max_depth \\ 8) when is_binary(symbol_id) do
    Graph.impact(graph.callers_by_callee, symbol_id, max_depth)
  end

  @doc "Returns strongly connected components in reverse-topological (callees-first) order."
  @spec sccs(t()) :: [[String.t()]]
  def sccs(%__MODULE__{graph: graph}), do: graph.sccs

  @doc """
  Searches components using BM25 full-text scoring with optional filters
  (`:app`, `:kind`, `:path`, `:callable_only`, `:limit`).
  """
  @spec search(t(), String.t(), keyword()) :: [%{component: Component.t(), score: float()}]
  def search(%__MODULE__{} = index, query, opts \\ []) when is_binary(query) do
    started = System.monotonic_time()
    limit = Keyword.get(opts, :limit, 50)
    app = Keyword.get(opts, :app)
    kind = Keyword.get(opts, :kind)
    path_prefix = Keyword.get(opts, :path)
    callable_only = Keyword.get(opts, :callable_only, false)

    results =
      index.bm25
      |> BM25.search(query, limit: limit * 4)
      |> Enum.flat_map(fn {id, score} ->
        case Map.get(index.components, id) do
          %Component{} = comp ->
            if (is_nil(app) or comp.app == app) and
                 (is_nil(kind) or comp.kind == kind) and
                 (is_nil(path_prefix) or String.starts_with?(comp.path, path_prefix)) and
                 (not callable_only or comp.callable?) do
              [%{component: comp, score: score}]
            else
              []
            end

          nil ->
            []
        end
      end)
      |> Enum.take(limit)

    emit_telemetry(:query, started, {:ok, results}, %{kind: :search})
    results
  end

  @doc "Finds references to `symbol_id` (both call edges and test files mentioning it)."
  @spec references(t(), String.t()) :: [
          %{from: String.t(), path: String.t() | nil, line: pos_integer() | nil, kind: atom()}
        ]
  def references(%__MODULE__{graph: graph}, symbol_id) when is_binary(symbol_id) do
    graph.call_edges
    |> Enum.filter(&(&1.to == symbol_id))
    |> Enum.map(fn edge ->
      %{from: edge.from, path: edge.path, line: edge.line, kind: edge.kind}
    end)
    |> Enum.sort_by(&{&1.path, &1.line, &1.from})
  end

  @doc "Finds test components that call or mention `component_id`."
  @spec referencing_tests(t(), String.t()) :: [Component.t()]
  def referencing_tests(%__MODULE__{} = index, component_id) when is_binary(component_id) do
    direct_callers = MapSet.new(callers(index, component_id))
    comp = Map.get(index.components, component_id)
    needle = if comp, do: comp.name, else: component_id

    index.components
    |> Map.values()
    |> Enum.filter(fn c ->
      test_file?(c.path) and
        (MapSet.member?(direct_callers, c.id) or
           String.contains?(c.source_text || "", needle))
    end)
    |> Enum.sort_by(&{&1.path, &1.start_line})
  end

  defp test_file?(path) do
    String.starts_with?(path, "test/") or String.contains?(path, "/test/") or
      String.ends_with?(path, "_test.exs")
  end

  defp parse_files_parallel(file_entries, opts) do
    max_conc = Keyword.get(opts, :max_concurrency, min(System.schedulers_online(), 16))

    AB.Index.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(
      file_entries,
      fn entry ->
        Process.flag(:max_heap_size, %{
          size: @max_worker_heap_words,
          kill: true,
          error_logger: false
        })

        parse_single_file(entry, opts)
      end,
      max_concurrency: max_conc,
      timeout: @parse_timeout_ms,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.reduce(%{}, fn
      {:ok, {:ok, parsed}}, acc -> Map.put(acc, parsed.path, parsed)
      _other, acc -> acc
    end)
  end

  defp parse_single_file(%{rel_path: rel_path, abs_path: abs_path, language: lang}, opts) do
    case Ingest.read_source(abs_path, opts) do
      {:ok, source} ->
        case lang do
          :elixir -> ElixirParser.parse(rel_path, source)
          :erlang -> ErlangParser.parse_file(rel_path, abs_path, source)
          :other -> {:skip, :unsupported}
        end

      other ->
        other
    end
  end

  defp apply_change(root, %{kind: :renamed, from: from, to: to}, files_acc, opts) do
    from_norm = normalize_rel(from)
    to_norm = normalize_rel(to)
    without_old = Map.delete(files_acc, from_norm)
    reparse_rel_path(root, to_norm, without_old, opts)
  end

  defp apply_change(_root, %{kind: :deleted, path: path}, files_acc, _opts) do
    Map.delete(files_acc, normalize_rel(path))
  end

  defp apply_change(root, %{kind: kind, path: path}, files_acc, opts)
       when kind in [:added, :modified] do
    reparse_rel_path(root, normalize_rel(path), files_acc, opts)
  end

  defp reparse_rel_path(root, rel_path, files_acc, opts) do
    abs_path = Path.join(root, rel_path)
    lang = Ingest.language_for(rel_path)

    case parse_single_file(%{rel_path: rel_path, abs_path: abs_path, language: lang}, opts) do
      {:ok, parsed} -> Map.put(files_acc, rel_path, parsed)
      _ -> Map.delete(files_acc, rel_path)
    end
  end

  defp assemble_index(root, files_map, external_components, external_edges, opts) do
    {components, raw_calls, base_edges} =
      Enum.reduce(files_map, {external_components, [], external_edges}, fn {_path, parsed},
                                                                           {c_acc, r_acc, e_acc} ->
        next_c =
          Enum.reduce(parsed.components, c_acc, fn comp, inner ->
            Map.put(inner, comp.id, comp)
          end)

        {next_c, parsed.raw_calls ++ r_acc, parsed.edges ++ e_acc}
      end)

    graph = Graph.resolve(components, raw_calls, base_edges)
    # Build BM25 over callable components and modules; search filters callable_only when needed.
    bm25 = BM25.build(Map.values(components))

    ets = :ets.new(:ab_index_read_model, [:set, :public, read_concurrency: true])

    Enum.each(components, fn {id, comp} ->
      :ets.insert(ets, {{:component, id}, comp})
    end)

    Enum.each(graph.callees_by_caller, fn {id, list} ->
      :ets.insert(ets, {{:callees, id}, list})
    end)

    Enum.each(graph.callers_by_callee, fn {id, list} ->
      :ets.insert(ets, {{:callers, id}, list})
    end)

    :ets.insert(ets, {:bm25, bm25})

    components
    |> Map.values()
    |> Enum.group_by(& &1.name)
    |> Enum.each(fn {name, comps} ->
      sorted = Enum.sort_by(comps, &{&1.path, &1.start_line, &1.id})
      :ets.insert(ets, {{:by_name, name}, sorted})
    end)

    components
    |> Map.values()
    |> Enum.group_by(& &1.path)
    |> Enum.each(fn {path, comps} ->
      sorted = Enum.sort_by(comps, &{&1.start_line, &1.id})
      :ets.insert(ets, {{:file_components, path}, sorted})
    end)

    graph.call_edges
    |> Enum.group_by(& &1.to)
    |> Enum.each(fn {to_id, edges} ->
      refs =
        edges
        |> Enum.map(fn edge ->
          %{from: edge.from, path: edge.path, line: edge.line, kind: edge.kind}
        end)
        |> Enum.sort_by(&{&1.path, &1.line, &1.from})

      :ets.insert(ets, {{:references, to_id}, refs})
    end)

    %__MODULE__{
      root: root,
      ets: ets,
      files: files_map,
      components: components,
      graph: graph,
      bm25: bm25,
      external_edges: external_edges,
      external_components: external_components,
      opts: opts
    }
  end

  defp snapshot_from_index(%__MODULE__{} = index) do
    %{
      root: index.root,
      files: index.files,
      external_components: index.external_components,
      external_edges: index.external_edges
    }
  end

  defp git_changes(root, base_ref) do
    with {:ok, exe} <- Executable.resolve("git"),
         {:ok, launch} <-
           Executable.prepare(exe, ["-C", root, "diff", "--name-status", base_ref], ""),
         {:ok, job} <- AB.Process.start(launch, timeout: 10_000, format: :lines) do
      collect_git_lines(job, [])
    end
  end

  defp collect_git_lines(job, acc) do
    case AB.Process.next(job, 10_000) do
      {:ok, {:line, line}} ->
        collect_git_lines(job, [line | acc])

      {:ok, {:exit, 0}} ->
        changes =
          acc
          |> Enum.reverse()
          |> Enum.flat_map(&parse_git_status_line/1)

        {:ok, changes}

      {:ok, {:exit, status}} ->
        {:error, {:git_diff_failed, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_git_status_line(line) do
    case String.split(line, "\t") do
      ["R" <> _, from, to] -> [%{kind: :renamed, from: from, to: to}]
      ["A", path] -> [%{kind: :added, path: path}]
      ["M", path] -> [%{kind: :modified, path: path}]
      ["D", path] -> [%{kind: :deleted, path: path}]
      _ -> []
    end
  end

  defp normalize_rel(path) do
    path |> String.replace("\\", "/") |> String.trim_leading("./")
  end

  defp ets_lookup(nil, _key), do: :error

  defp ets_lookup(ets, key) do
    case :ets.lookup(ets, key) do
      [{^key, val}] -> {:ok, val}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp emit_telemetry(event, started, result, meta) do
    duration = System.monotonic_time() - started
    outcome = if match?({:ok, _}, result), do: :ok, else: :error

    :telemetry.execute(
      [:ab, :index, event],
      %{duration: duration},
      Map.merge(meta, %{outcome: outcome, rung: 20})
    )
  end
end
