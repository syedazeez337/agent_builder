defmodule AB.Web.Explorer.Workspace do
  @moduledoc """
  Supervised multi-repository workspace for the Native Code Explorer (Rungs 23 & 24).

  Manages indexed repositories (`AB.Index`), fuzzy file and symbol matching,
  safe source reading (`AB.Source`), git blame/history/churn/diff via `AB.Process`,
  and live BEAM supervision/process tree inspection.
  """

  use GenServer

  alias AB.Index
  alias AB.Platform.{Executable, Files}
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Source

  @call_timeout 30_000
  @git_timeout 10_000

  @type repo_entry :: %{
          id: String.t(),
          name: String.t(),
          root: String.t(),
          index: Index.t()
        }

  @doc "Starts the Explorer workspace manager."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Registers and indexes a repository at `root` under `id`."
  @spec add_repo(String.t(), Path.t(), keyword()) :: {:ok, repo_entry()} | {:error, term()}
  def add_repo(id, root, opts \\ []) when is_binary(id) and is_binary(root) do
    server = Keyword.get(opts, :server, __MODULE__)
    name = Keyword.get(opts, :name, Path.basename(root))
    GenServer.call(server, {:add_repo, id, name, root, opts}, @call_timeout)
  end

  @doc "Removes a repository from the workspace and closes its index."
  @spec remove_repo(String.t(), GenServer.server()) :: :ok
  def remove_repo(id, server \\ __MODULE__) when is_binary(id) do
    GenServer.call(server, {:remove_repo, id}, @call_timeout)
  end

  @doc "Lists all registered repositories (id, name, root)."
  @spec list_repos(GenServer.server()) :: [%{id: String.t(), name: String.t(), root: String.t()}]
  def list_repos(server \\ __MODULE__) do
    GenServer.call(server, :list_repos, @call_timeout)
  end

  @doc "Fetches a registered repository entry including its `AB.Index.t()`."
  @spec get_repo(String.t(), GenServer.server()) :: {:ok, repo_entry()} | {:error, :not_found}
  def get_repo(id, server \\ __MODULE__) when is_binary(id) do
    GenServer.call(server, {:get_repo, id}, @call_timeout)
  end

  @doc "Clears all repositories (primarily for tests)."
  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__) do
    GenServer.call(server, :reset, @call_timeout)
  end

  @doc "Opens a file within `repo.root` and builds an `AB.Source` highlighted document."
  @spec open_document(repo_entry(), String.t(), keyword()) ::
          {:ok, Source.document()} | {:error, term()}
  def open_document(%{root: root}, rel_path, opts \\ []) when is_binary(rel_path) do
    with {:ok, norm_root} <- PlatformPath.normalize(root),
         abs_path = Path.join(norm_root, rel_path),
         {:ok, norm_abs} <- PlatformPath.normalize(abs_path),
         {:ok, true} <- PlatformPath.within?(norm_root, norm_abs),
         {:ok, bytes} <- Files.read(norm_abs, retries: 1) do
      Source.build(rel_path, bytes, opts)
    else
      {:ok, false} -> {:error, :outside_root}
      {:error, _} = err -> err
    end
  end

  @doc "Fuzzy-matches file paths or symbol IDs against `query`."
  @spec fuzzy_filter([String.t()], String.t(), pos_integer()) :: [String.t()]
  def fuzzy_filter(items, query, limit \\ 50)
  def fuzzy_filter(items, "", limit), do: Enum.take(items, limit)

  def fuzzy_filter(items, query, limit) when is_list(items) and is_binary(query) do
    q = String.downcase(String.trim(query))

    items
    |> Enum.flat_map(fn item ->
      case fuzzy_score(String.downcase(item), q) do
        nil -> []
        score -> [{score, item}]
      end
    end)
    |> Enum.sort_by(fn {score, item} -> {-score, item} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  @doc "Runs `git log` for `rel_path` in `root` via `AB.Process`."
  @spec git_history(Path.t(), String.t(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def git_history(root, rel_path, limit \\ 10) do
    args = [
      "-C",
      root,
      "log",
      "-n",
      Integer.to_string(limit),
      "--pretty=format:%h|%an|%ad|%s",
      "--date=short",
      "--",
      rel_path
    ]

    with {:ok, lines} <- run_git(args) do
      entries =
        Enum.flat_map(lines, fn line ->
          case String.split(line, "|", parts: 4) do
            [sha, author, date, subject] ->
              [%{sha: sha, author: author, date: date, subject: subject}]

            _ ->
              []
          end
        end)

      {:ok, entries}
    end
  end

  @doc "Runs `git blame --line-porcelain` summary for `rel_path` lines `start_line..end_line`."
  @spec git_blame(Path.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, term()}
  def git_blame(root, rel_path, start_line, end_line) do
    range = "#{max(start_line, 1)},#{max(end_line, start_line)}"
    run_git(["-C", root, "blame", "-L", range, "--", rel_path])
  end

  @doc "Returns per-file commit churn counts via `git log --name-only`."
  @spec git_churn(Path.t(), pos_integer()) ::
          {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def git_churn(root, max_commits \\ 100) do
    args = [
      "-C",
      root,
      "log",
      "-n",
      Integer.to_string(max_commits),
      "--pretty=format:",
      "--name-only"
    ]

    with {:ok, lines} <- run_git(args) do
      counts =
        lines
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.frequencies()

      {:ok, counts}
    end
  end

  @doc "Returns unified git diff for `root` against `base_ref` (default `HEAD`)."
  @spec git_diff(Path.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def git_diff(root, base_ref \\ "HEAD") do
    with {:ok, lines} <- run_git(["-C", root, "diff", base_ref]) do
      {:ok, Enum.join(lines, "\n")}
    end
  end

  @doc "Inspects live BEAM applications and supervision trees on `target_node` (defaults to `node()`)."
  @spec live_supervision_snapshot(node()) ::
          {:ok, %{nodes: [map()], edges: [{String.t(), String.t()}]}}
  def live_supervision_snapshot(target_node \\ node()) do
    apps =
      if target_node == node() do
        Application.started_applications()
      else
        case :rpc.call(target_node, Application, :started_applications, [], 3_000) do
          list when is_list(list) -> list
          _ -> []
        end
      end

    root_id = "node:#{target_node}"

    {nodes, edges} =
      Enum.reduce(apps, {[%{id: root_id, label: to_string(target_node)}], []}, fn {app, _desc,
                                                                                   _vsn},
                                                                                  {n_acc, e_acc} ->
        app_id = "app:#{app}"
        app_node = %{id: app_id, label: Atom.to_string(app)}
        children = inspect_app_children(target_node, app)

        child_nodes =
          Enum.map(children, fn {cid, label} -> %{id: cid, label: label} end)

        child_edges =
          Enum.map(children, fn {cid, _label} -> {app_id, cid} end)

        {[app_node | child_nodes] ++ n_acc, [{root_id, app_id} | child_edges] ++ e_acc}
      end)

    {:ok, %{nodes: Enum.uniq_by(nodes, & &1.id), edges: Enum.uniq(edges)}}
  end

  # --- GenServer ---

  @impl true
  def init(_opts) do
    Process.set_label(:ab_explorer_workspace)
    {:ok, %{repos: %{}, order: []}}
  end

  @impl true
  def handle_call({:add_repo, id, name, root, opts}, _from, state) do
    index_opts = Keyword.drop(opts, [:server, :name])

    case Index.build(root, index_opts) do
      {:ok, idx} ->
        if existing = Map.get(state.repos, id), do: Index.close(existing.index)
        entry = %{id: id, name: name, root: idx.root, index: idx}
        order = if id in state.order, do: state.order, else: state.order ++ [id]
        {:reply, {:ok, entry}, %{state | repos: Map.put(state.repos, id, entry), order: order}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove_repo, id}, _from, state) do
    case Map.pop(state.repos, id) do
      {nil, _} ->
        {:reply, :ok, state}

      {entry, rest} ->
        Index.close(entry.index)
        {:reply, :ok, %{state | repos: rest, order: List.delete(state.order, id)}}
    end
  end

  def handle_call(:list_repos, _from, state) do
    list =
      Enum.map(state.order, fn id ->
        r = Map.fetch!(state.repos, id)
        %{id: r.id, name: r.name, root: r.root}
      end)

    {:reply, list, state}
  end

  def handle_call({:get_repo, id}, _from, state) do
    case Map.fetch(state.repos, id) do
      {:ok, entry} -> {:reply, {:ok, entry}, state}
      :error -> {:reply, {:error, :not_found}, state}
    end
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

  defp inspect_app_children(target_node, app) do
    master =
      if target_node == node() do
        :application_controller.get_master(app)
      else
        case :rpc.call(target_node, :application_controller, :get_master, [app], 1_000) do
          pid when is_pid(pid) -> pid
          _ -> :undefined
        end
      end

    case master do
      pid when is_pid(pid) ->
        [{"proc:#{app}:master", "#{app} (master)"}]

      _ ->
        []
    end
  end

  defp run_git(args) do
    with {:ok, exe} <- Executable.resolve("git"),
         {:ok, launch} <- Executable.prepare(exe, args, ""),
         {:ok, job} <- AB.Process.start(launch, timeout: @git_timeout, format: :lines) do
      collect_lines(job, [])
    end
  end

  defp collect_lines(job, acc) do
    case AB.Process.next(job, @git_timeout) do
      {:ok, {:line, line}} -> collect_lines(job, [line | acc])
      {:ok, {:exit, 0}} -> {:ok, Enum.reverse(acc)}
      {:ok, {:exit, code}} -> {:error, {:git_exit, code}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fuzzy_score(haystack, needle) do
    cond do
      haystack == needle -> 1_000
      String.contains?(haystack, needle) -> 500 - byte_size(haystack)
      subsequence?(haystack, needle) -> 100 - byte_size(haystack)
      true -> nil
    end
  end

  defp subsequence?(_haystack, ""), do: true
  defp subsequence?("", _needle), do: false

  defp subsequence?(<<c, h_rest::binary>>, <<c, n_rest::binary>>),
    do: subsequence?(h_rest, n_rest)

  defp subsequence?(<<_, h_rest::binary>>, needle), do: subsequence?(h_rest, needle)
end
