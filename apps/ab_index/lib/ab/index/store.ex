defmodule AB.Index.Store do
  @moduledoc """
  Supervised per-repository index server registered in `AB.Index.Registry` (B1, B5, B13).

  Holds the active `AB.Index.t()` for a repository root, serves reads through
  its ETS table without GenServer bottlenecks, and serializes incremental refreshes.
  """

  use GenServer

  @call_timeout_ms 30_000

  @doc "Starts a supervised store for `repo_id` rooted at `root`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    repo_id = Keyword.fetch!(opts, :repo_id)
    GenServer.start_link(__MODULE__, opts, name: via(repo_id))
  end

  @doc "Starts a store under `AB.Index.StoreSupervisor`."
  @spec ensure_started(String.t(), Path.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(repo_id, root, opts \\ []) when is_binary(repo_id) and is_binary(root) do
    spec = {__MODULE__, Keyword.merge(opts, repo_id: repo_id, root: root)}

    case DynamicSupervisor.start_child(AB.Index.StoreSupervisor, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc "Returns the current `AB.Index.t()` handle for `repo_id`."
  @spec get(String.t(), timeout()) :: {:ok, AB.Index.t()} | {:error, term()}
  def get(repo_id, timeout \\ @call_timeout_ms) when is_binary(repo_id) do
    GenServer.call(via(repo_id), :get, timeout)
  end

  @doc "Applies incremental changes to the repository index."
  @spec refresh(String.t(), [AB.Index.change()], timeout()) ::
          {:ok, AB.Index.t()} | {:error, term()}
  def refresh(repo_id, changes, timeout \\ @call_timeout_ms)
      when is_binary(repo_id) and is_list(changes) do
    GenServer.call(via(repo_id), {:refresh, changes}, timeout)
  end

  @doc "Rebuilds the repository index from scratch."
  @spec rebuild(String.t(), timeout()) :: {:ok, AB.Index.t()} | {:error, term()}
  def rebuild(repo_id, timeout \\ @call_timeout_ms) when is_binary(repo_id) do
    GenServer.call(via(repo_id), :rebuild, timeout)
  end

  @doc "Returns the Registry via tuple for `repo_id`."
  @spec via(String.t()) :: {:via, Registry, {AB.Index.Registry, String.t()}}
  def via(repo_id), do: {:via, Registry, {AB.Index.Registry, repo_id}}

  @impl true
  def init(opts) do
    repo_id = Keyword.fetch!(opts, :repo_id)
    root = Keyword.fetch!(opts, :root)
    Process.set_label({:ab_index_store, repo_id})
    Logger.metadata(rung: 20, repo_id: repo_id)

    index_opts = Keyword.drop(opts, [:repo_id, :root])

    case AB.Index.build(root, index_opts) do
      {:ok, index} ->
        {:ok, %{repo_id: repo_id, root: root, index_opts: index_opts, index: index}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:get, _from, state) do
    {:reply, {:ok, state.index}, state}
  end

  def handle_call({:refresh, changes}, _from, state) do
    {:ok, next} = AB.Index.refresh(state.index, changes)
    {:reply, {:ok, next}, %{state | index: next}}
  end

  def handle_call(:rebuild, _from, state) do
    AB.Index.close(state.index)

    case AB.Index.build(state.root, state.index_opts) do
      {:ok, next} -> {:reply, {:ok, next}, %{state | index: next}}
      {:error, _} = err -> {:reply, err, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state[:index], do: AB.Index.close(state.index)
    :ok
  end
end
