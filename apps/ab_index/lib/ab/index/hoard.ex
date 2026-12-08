defmodule AB.Index.Hoard do
  @moduledoc """
  Searchable working-example hoard and recombination index (#126).

  Registers named read-only reference repositories (working examples, recipes,
  or reference clones) completely separate from any active git worktree so
  agents and humans can search and recombine proven patterns across projects.
  """

  use GenServer

  alias AB.Index
  alias AB.Index.Component

  @call_timeout 30_000

  @type repo_summary :: %{
          id: String.t(),
          root: String.t(),
          description: String.t(),
          tags: [String.t()],
          file_count: non_neg_integer(),
          component_count: non_neg_integer()
        }

  @type search_hit :: %{
          repo_id: String.t(),
          tags: [String.t()],
          component: Component.t(),
          score: float()
        }

  @doc "Starts the Hoard server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Indexes and registers a read-only example repository under `id`."
  @spec register(String.t(), Path.t(), keyword()) :: {:ok, repo_summary()} | {:error, term()}
  def register(id, root, opts \\ []) when is_binary(id) and is_binary(root) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:register, id, root, opts}, @call_timeout)
  end

  @doc "Unregisters `id` and closes its index."
  @spec unregister(String.t(), GenServer.server()) :: :ok
  def unregister(id, server \\ __MODULE__) when is_binary(id) do
    GenServer.call(server, {:unregister, id}, @call_timeout)
  end

  @doc "Lists all registered working-example repositories."
  @spec list(GenServer.server()) :: [repo_summary()]
  def list(server \\ __MODULE__) do
    GenServer.call(server, :list, @call_timeout)
  end

  @doc """
  Searches across registered working-example repositories using BM25.

  ## Options
  * `:repo` - restrict to one registered repo ID
  * `:tag` - restrict to repos carrying this tag
  * `:kind` - restrict to a `Component.kind()`
  * `:limit` - max results (default `20`)
  * `:server` - hoard server name (default `AB.Index.Hoard`)
  """
  @spec search(String.t(), keyword()) :: [search_hit()]
  def search(query, opts \\ []) when is_binary(query) and is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:search, query, opts}, @call_timeout)
  end

  @doc "Clears all registered repos (primarily for tests)."
  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__) do
    GenServer.call(server, :reset, @call_timeout)
  end

  @impl true
  def init(_opts) do
    Process.set_label(:ab_index_hoard)
    {:ok, %{repos: %{}, order: []}}
  end

  @impl true
  def handle_call({:register, id, root, opts}, _from, state) do
    index_opts = Keyword.drop(opts, [:server, :tags, :description])

    case Index.build(root, index_opts) do
      {:ok, idx} ->
        if existing = Map.get(state.repos, id), do: Index.close(existing.index)

        entry = %{
          id: id,
          root: idx.root,
          description: Keyword.get(opts, :description, ""),
          tags: Keyword.get(opts, :tags, []),
          index: idx
        }

        order = if id in state.order, do: state.order, else: state.order ++ [id]
        next = %{state | repos: Map.put(state.repos, id, entry), order: order}
        {:reply, {:ok, summarize(entry)}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:unregister, id}, _from, state) do
    case Map.pop(state.repos, id) do
      {nil, _} ->
        {:reply, :ok, state}

      {entry, rest} ->
        Index.close(entry.index)
        {:reply, :ok, %{state | repos: rest, order: List.delete(state.order, id)}}
    end
  end

  def handle_call(:list, _from, state) do
    list = Enum.map(state.order, fn id -> state.repos |> Map.fetch!(id) |> summarize() end)
    {:reply, list, state}
  end

  def handle_call({:search, query, opts}, _from, state) do
    repo_filter = Keyword.get(opts, :repo)
    tag_filter = Keyword.get(opts, :tag)
    kind_filter = Keyword.get(opts, :kind)
    limit = Keyword.get(opts, :limit, 20)

    search_opts =
      [limit: limit]
      |> then(fn o -> if kind_filter, do: Keyword.put(o, :kind, kind_filter), else: o end)

    hits =
      state.order
      |> Enum.map(&Map.fetch!(state.repos, &1))
      |> Enum.filter(fn entry ->
        (is_nil(repo_filter) or entry.id == repo_filter) and
          (is_nil(tag_filter) or tag_filter in entry.tags)
      end)
      |> Enum.flat_map(fn entry ->
        entry.index
        |> Index.search(query, search_opts)
        |> Enum.map(fn %{component: comp, score: score} ->
          %{repo_id: entry.id, tags: entry.tags, component: comp, score: score}
        end)
      end)
      |> Enum.sort_by(fn %{score: s, repo_id: r, component: c} -> {-s, r, c.id} end)
      |> Enum.take(limit)

    {:reply, hits, state}
  end

  def handle_call(:reset, _from, state) do
    Enum.each(state.repos, fn {_id, entry} -> Index.close(entry.index) end)
    {:reply, :ok, %{repos: %{}, order: []}}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.repos, fn {_id, entry} -> Index.close(entry.index) end)
    :ok
  end

  defp summarize(entry) do
    %{
      id: entry.id,
      root: entry.root,
      description: entry.description,
      tags: entry.tags,
      file_count: map_size(entry.index.files),
      component_count: map_size(entry.index.components)
    }
  end
end
