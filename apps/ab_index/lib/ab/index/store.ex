defmodule AB.Index.Store do
  @moduledoc """
  Supervised per-repository index server registered in `AB.Index.Registry`
  (B1, B5, B13, #165).

  Holds the active `AB.Index.t()` for a repository root under bounded memory
  (`max_heap_size`), publishes lightweight ETS-backed `AB.Index.Handle`
  generation handles for lock-free <5 ms reads, and serializes incremental
  read-after-write refreshes on file edits.
  """

  use GenServer

  alias AB.Index.Handle
  alias AB.Platform.Path, as: PlatformPath

  @call_timeout_ms 30_000
  @max_heap_words 32_000_000

  @doc "Child spec for `DynamicSupervisor` (`restart: :transient` for W1 isolation)."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      shutdown: 5_000
    }
  end

  @doc "Starts a supervised store for `repo_id` rooted at `root`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    repo_id = Keyword.fetch!(opts, :repo_id)

    GenServer.start_link(__MODULE__, opts,
      name: via(repo_id),
      spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
    )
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

  @doc """
  Ensures a supervised store is running for `root` and returns a lightweight
  ETS generation `AB.Index.Handle`.
  """
  @spec ensure_handle(Path.t(), keyword()) :: {:ok, Handle.t()} | {:error, term()}
  def ensure_handle(root, opts \\ []) when is_binary(root) and is_list(opts) do
    with {:ok, norm_root} <- PlatformPath.normalize(root),
         repo_id <- repo_id_for_root(norm_root),
         {:ok, _pid} <- ensure_started(repo_id, norm_root, opts) do
      handle(repo_id)
    end
  end

  @doc "Returns the current lightweight `AB.Index.Handle` for `repo_id`."
  @spec handle(String.t(), timeout()) :: {:ok, Handle.t()} | {:error, term()}
  def handle(repo_id, timeout \\ @call_timeout_ms) when is_binary(repo_id) do
    GenServer.call(via(repo_id), :handle, timeout)
  catch
    :exit, reason -> {:error, {:store_unavailable, reason}}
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

  @doc """
  Immediately refreshes the index store for `root` when `abs_or_rel_path` is
  created, edited, or deleted (read-after-write consistency).

  No-ops cleanly when no store is currently running for `root`.
  """
  @spec invalidate_path(Path.t(), Path.t()) :: :ok | {:ok, Handle.t()} | {:error, term()}
  def invalidate_path(root, path) when is_binary(root) and is_binary(path) do
    with {:ok, norm_root} <- PlatformPath.normalize(root),
         repo_id <- repo_id_for_root(norm_root),
         [{pid, _}] <- Registry.lookup(AB.Index.Registry, repo_id) do
      rel = relative_to_root(norm_root, path)
      kind = if File.exists?(Path.join(norm_root, rel)), do: :modified, else: :deleted

      try do
        GenServer.call(pid, {:refresh_handle, [%{kind: kind, path: rel}]}, @call_timeout_ms)
      catch
        :exit, _ -> :ok
      end
    else
      _ -> :ok
    end
  end

  @doc "Rebuilds the repository index from scratch."
  @spec rebuild(String.t(), timeout()) :: {:ok, AB.Index.t()} | {:error, term()}
  def rebuild(repo_id, timeout \\ @call_timeout_ms) when is_binary(repo_id) do
    GenServer.call(via(repo_id), :rebuild, timeout)
  end

  @doc "Returns the deterministic `repo_id` for a normalized root path."
  @spec repo_id_for_root(Path.t()) :: String.t()
  def repo_id_for_root(norm_root) when is_binary(norm_root) do
    hash =
      :crypto.hash(:sha256, String.downcase(norm_root))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "repo_" <> hash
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
        {:ok,
         %{
           repo_id: repo_id,
           root: root,
           index_opts: index_opts,
           index: index,
           generation: 1
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:handle, _from, state) do
    {:reply, {:ok, make_handle(state)}, state}
  end

  def handle_call(:get, _from, state) do
    {:reply, {:ok, state.index}, state}
  end

  def handle_call({:refresh, changes}, _from, state) do
    {:ok, next} = AB.Index.refresh(state.index, changes)
    next_state = %{state | index: next, generation: state.generation + 1}
    {:reply, {:ok, next}, next_state}
  end

  def handle_call({:refresh_handle, changes}, _from, state) do
    {:ok, next} = AB.Index.refresh(state.index, changes)
    next_state = %{state | index: next, generation: state.generation + 1}
    {:reply, {:ok, make_handle(next_state)}, next_state}
  end

  def handle_call(:rebuild, _from, state) do
    AB.Index.close(state.index)

    case AB.Index.build(state.root, state.index_opts) do
      {:ok, next} ->
        next_state = %{state | index: next, generation: state.generation + 1}
        {:reply, {:ok, next}, next_state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    if state[:index], do: AB.Index.close(state.index)
    :ok
  end

  defp make_handle(state) do
    %Handle{
      repo_id: state.repo_id,
      root: state.root,
      generation: state.generation,
      ets: state.index.ets
    }
  end

  defp relative_to_root(norm_root, path) do
    norm_path =
      case PlatformPath.normalize(path) do
        {:ok, p} -> p
        _ -> String.replace(path, "\\", "/")
      end

    prefix = String.trim_trailing(norm_root, "/") <> "/"

    if String.starts_with?(String.downcase(norm_path), String.downcase(prefix)) do
      binary_part(norm_path, byte_size(prefix), byte_size(norm_path) - byte_size(prefix))
    else
      String.trim_leading(norm_path, "./")
    end
  end
end
