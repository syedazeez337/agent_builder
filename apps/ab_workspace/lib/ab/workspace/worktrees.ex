defmodule AB.Workspace.Worktrees do
  @moduledoc false

  alias AB.Observe.{Clock, Fault}
  alias AB.Platform.{Files, Retry}
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Workspace.Git
  alias AB.Workspace.Git.Parser

  @windows_max_cwd_units 259
  @windows_max_gitdir_bytes 227
  @issue_dir ~r/\A(?:w-[a-z2-7]{26}|issue-[a-f0-9]{64})\z/

  @type tree :: %{issue: String.t(), path: String.t(), base: String.t()}

  @spec configure(Git.t(), String.t(), String.t()) :: {:ok, Git.t()} | {:error, term()}
  def configure(git, common, root) do
    admin = Path.join(common, "ab-workspace")
    hooks = Path.join(admin, "empty-hooks")

    with {:ok, entries} <- Git.worktrees(git),
         :ok <- safe_root(root, common, entries),
         :ok <- directory(admin),
         :ok <- directory(hooks),
         {:ok, []} <- File.ls(hooks),
         :ok <- directory(root),
         :ok <- directory(state(root)),
         :ok <- bind_root(Path.join(admin, "root"), root) do
      {:ok, %{git | hooks: hooks}}
    else
      {:ok, [_ | _]} -> {:error, :unsafe_hooks_directory}
      {:error, _reason} = error -> error
    end
  end

  @spec create(Git.t(), String.t(), term(), term()) :: {:ok, tree()} | {:error, term()}
  def create(git, root, issue, base) do
    with true <- Parser.oid?(base) || {:error, :invalid_base},
         {:ok, path} <- issue_path(root, issue),
         tree = %{issue: issue, path: path, base: base},
         {:ok, registered} <- entry(git, tree.path),
         :ok <- pin(git, root, tree, registered),
         :ok <- ensure_registered(git, root, tree, registered),
         :ok <- finish(git, root, tree) do
      {:ok, tree}
    end
  end

  @spec lookup(Git.t(), String.t(), term()) :: {:ok, tree()} | {:error, term()}
  def lookup(git, root, issue) do
    with {:ok, tree} <- pinned(root, issue),
         {:ok, true} <- ready?(root, tree),
         {:ok, registered} <- entry(git, tree.path),
         :ok <- validate_registered(registered, tree),
         :ok <- backlink(git, tree) do
      {:ok, tree}
    else
      {:ok, false} -> {:error, :incomplete_worktree}
      {:error, _reason} = error -> error
    end
  end

  @spec remove(Git.t(), String.t(), term()) :: {:ok, :removed} | {:error, term()}
  def remove(git, root, issue) do
    git = %{git | deadline: Clock.monotonic_time(git.clock) + git.timeout}

    with {:ok, tree} <- pinned(root, issue),
         {:ok, registered} <- entry(git, tree.path),
         :ok <- remove_entry(git, tree, registered),
         :ok <- Fault.point([:workspace, :after_remove]),
         :ok <- remove_marker(git, marker(root, tree, ".ready")),
         :ok <- remove_marker(git, marker(root, tree, ".base")) do
      {:ok, :removed}
    else
      {:error, :not_found} -> {:ok, :removed}
      {:error, _reason} = error -> error
    end
  end

  defp pin(git, root, tree, registered) do
    case pinned(root, tree.issue) do
      {:ok, %{base: base}} when base == tree.base ->
        :ok

      {:ok, _other} ->
        {:error, :base_mismatch}

      {:error, :not_found} ->
        with true <- is_nil(registered) || {:error, :occupied_worktree_path},
             :ok <- validate_new_path(git.repo, tree.path),
             :ok <- missing(tree.path),
             {:ok, commit} <- Git.rev_parse(git, tree.base <> "^{commit}"),
             true <- commit == tree.base || {:error, :invalid_base},
             {:ok, _path} <- Files.write_new(marker(root, tree, ".base"), tree.base) do
          :ok
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp ensure_registered(git, root, tree, nil) do
    with :ok <- empty_or_missing(tree.path),
         :ok <- remove_marker(git, marker(root, tree, ".ready")),
         {:ok, _} <-
           Git.success(git, :worktree_add, [
             "worktree",
             "add",
             "--quiet",
             "--detach",
             "--no-checkout",
             "--",
             tree.path,
             tree.base
           ]),
         :ok <- Fault.point([:workspace, :after_register]) do
      backlink(git, tree)
    end
  end

  defp ensure_registered(git, root, tree, registered) do
    case File.lstat(tree.path) do
      {:error, :enoent} ->
        with :ok <- git_remove(git, tree), do: ensure_registered(git, root, tree, nil)

      {:ok, %File.Stat{type: :directory}} ->
        case backlink(git, tree) do
          {:error, :missing_backlink} ->
            with :ok <- remove_empty_directory(git, tree.path),
                 :ok <- git_remove(git, tree) do
              ensure_registered(git, root, tree, nil)
            end

          :ok ->
            with :ok <- validate_registered(registered, tree),
                 do: recover_initializing_lock(git, root, tree, registered)

          {:error, _reason} = error ->
            error
        end

      {:ok, _} ->
        {:error, :occupied_worktree_path}

      {:error, _reason} = error ->
        error
    end
  end

  defp recover_initializing_lock(git, root, tree, %{lock: "initializing"}) do
    # The backlink and detached HEAD already match the durable pin. Git
    # can leave its initialization lock behind if it dies after linking.
    with {:ok, false} <- ready?(root, tree),
         {:ok, _} <- Git.success(git, :worktree_unlock, ["worktree", "unlock", "--", tree.path]) do
      :ok
    else
      {:ok, true} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp recover_initializing_lock(_git, _root, _tree, _registered), do: :ok

  defp finish(git, root, tree) do
    with {:ok, false} <- ready?(root, tree) do
      with :ok <- prepare_index(git, tree),
           :ok <- clean_index(git, tree),
           :ok <- Fault.point([:workspace, :after_index]),
           :ok <- checkout_index(git, tree),
           :ok <- Fault.point([:workspace, :after_checkout]),
           {:ok, :clean} <- Git.status(git, tree.path),
           {:ok, _} <- Files.write_new(marker(root, tree, ".ready"), "1") do
        :ok
      else
        {:ok, :dirty} -> {:error, :dirty_worktree}
        {:error, _reason} = error -> error
      end
    else
      {:ok, true} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp checkout_index(git, tree) do
    # A retry finds files from the first checkout. Git skips existing files
    # and returns 1. The status check still requires a complete, clean tree.
    case Git.run(git, :checkout_index, ["checkout-index", "--all", "--quiet"], dir: tree.path) do
      {:ok, {code, _}} when code in [0, 1] -> :ok
      {:ok, {code, output}} -> Git.exit_error(:checkout_index, code, output)
      {:error, _reason} = error -> error
    end
  end

  defp prepare_index(git, tree) do
    with {:ok, output} <-
           Git.success(
             git,
             :index_path,
             ["rev-parse", "--path-format=absolute", "--git-path", "index"],
             dir: tree.path
           ),
         {:ok, path} <- PlatformPath.normalize(Parser.chomp(output)) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :regular}} ->
          :ok

        {:error, :enoent} ->
          with {:ok, _} <- Git.success(git, :read_tree, ["read-tree", tree.base], dir: tree.path),
               do: :ok

        {:ok, _} ->
          {:error, :invalid_index}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp clean_index(git, tree) do
    args = ["diff", "--cached", "--quiet", "--no-ext-diff", tree.base, "--"]

    case Git.run(git, :diff_index, args, dir: tree.path) do
      {:ok, {0, _}} -> :ok
      {:ok, {1, _}} -> {:error, :dirty_worktree}
      {:ok, {code, output}} -> Git.exit_error(:diff_index, code, output)
      {:error, _reason} = error -> error
    end
  end

  defp remove_entry(_git, tree, nil), do: missing(tree.path)

  defp remove_entry(git, tree, registered) do
    case File.lstat(tree.path) do
      {:error, :enoent} ->
        git_remove(git, tree)

      {:ok, %File.Stat{type: :directory}} ->
        with :ok <- backlink(git, tree),
             :ok <- validate_registered(registered, tree),
             {:ok, :clean} <- Git.status(git, tree.path),
             :ok <- check_index_flags(git, tree) do
          git_remove(git, tree)
        else
          {:ok, :dirty} ->
            {:error, :dirty_worktree}

          {:error, :missing_backlink} ->
            with :ok <- remove_empty_directory(git, tree.path), do: git_remove(git, tree)

          {:error, _reason} = error ->
            error
        end

      {:ok, _} ->
        {:error, :occupied_worktree_path}

      {:error, _reason} = error ->
        error
    end
  end

  defp check_index_flags(git, tree) do
    with {:ok, output} <- Git.success(git, :index_flags, ["ls-files", "-v", "-z"], dir: tree.path) do
      if Enum.any?(:binary.split(output, <<0>>, [:global]), &hidden_index_entry?/1),
        do: {:error, :dirty_worktree},
        else: :ok
    end
  end

  defp hidden_index_entry?(<<flag, " ", _::binary>>), do: flag in ?a..?z or flag == ?S
  defp hidden_index_entry?(_entry), do: false

  defp git_remove(git, tree) do
    with {:ok, _} <- Git.success(git, :worktree_remove, ["worktree", "remove", "--", tree.path]),
         do: :ok
  end

  defp backlink(git, tree) do
    args = ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"]

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(Path.join(tree.path, ".git")),
         {:ok, output} <- Git.success(git, :worktree_backlink, args, dir: tree.path),
         {:ok, {top, common}} <- Parser.backlink(output, tree.path),
         {:ok, true} <- PlatformPath.equal?(top, tree.path),
         {:ok, true} <- PlatformPath.equal?(common, git.repo) do
      :ok
    else
      {:error, :enoent} -> {:error, :missing_backlink}
      {:error, _reason} = error -> error
      {:ok, _other} -> {:error, :invalid_worktree}
    end
  end

  defp validate_registered(%{detached: true, head: base}, %{base: base}), do: :ok
  defp validate_registered(nil, _tree), do: {:error, :incomplete_worktree}
  defp validate_registered(_entry, _tree), do: {:error, :worktree_head_changed}

  defp entry(git, path) do
    with {:ok, entries} <- Git.worktrees(git) do
      {:ok,
       Enum.find(entries, fn entry -> PlatformPath.equal?(entry.path, path) == {:ok, true} end)}
    end
  end

  @doc false
  @spec issue_path(String.t(), term()) :: {:ok, String.t()} | {:error, term()}
  def issue_path(root, issue) do
    if is_binary(issue) and byte_size(issue) in 1..256 and String.valid?(issue) and
         not String.contains?(issue, <<0>>) do
      resolve_issue_path(root, :crypto.hash(:sha256, issue))
    else
      {:error, :invalid_issue}
    end
  end

  defp resolve_issue_path(root, digest) do
    legacy = Path.join(root, "issue-" <> Base.encode16(digest, case: :lower))

    case File.lstat(marker(root, %{path: legacy}, ".base")) do
      {:ok, _} ->
        {:ok, legacy}

      {:error, :enoent} ->
        short = digest |> binary_part(0, 16) |> Base.encode32(case: :lower, padding: false)
        {:ok, Path.join(root, "w-" <> short)}

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @spec validate_new_path(String.t(), String.t(), AB.Platform.os_family()) ::
          :ok | {:error, :worktree_path_too_long}
  def validate_new_path(common, path, os \\ AB.Platform.os_family()) do
    gitdir = Path.join([common, "worktrees", Path.basename(path)])

    # Git for Windows uses a smaller byte buffer for the absolute GIT_DIR
    # passed to the status subprocess of worktree remove.
    if os == :windows and
         (byte_size(gitdir) > @windows_max_gitdir_bytes or
            byte_size(:unicode.characters_to_binary(path, :utf8, {:utf16, :little})) >
              2 * @windows_max_cwd_units) do
      {:error, :worktree_path_too_long}
    else
      :ok
    end
  end

  defp pinned(root, issue) do
    with {:ok, path} <- issue_path(root, issue),
         tree = %{issue: issue, path: path},
         {:ok, raw} <- read_marker(marker(root, tree, ".base")),
         {:ok, base} <- Parser.oid(raw) do
      {:ok, Map.put(tree, :base, base)}
    end
  end

  defp ready?(root, tree) do
    case read_marker(marker(root, tree, ".ready")) do
      {:ok, "1"} -> {:ok, true}
      {:ok, _} -> {:error, :invalid_workspace_state}
      {:error, :not_found} -> {:ok, false}
      {:error, _reason} = error -> error
    end
  end

  defp state(root), do: Path.join(root, ".state")
  defp marker(root, tree, suffix), do: Path.join(state(root), Path.basename(tree.path) <> suffix)

  defp read_marker(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size in 1..32_768 ->
        Files.read(path)

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, _reason} = error ->
        error

      {:ok, _} ->
        {:error, :invalid_workspace_state}
    end
  end

  defp safe_root(root, common, entries) do
    with :ok <- disjoint(root, common) do
      Enum.reduce_while(entries, :ok, fn entry, :ok ->
        case disjoint(root, entry.path) do
          :ok ->
            {:cont, :ok}

          {:error, :overlapping_worktree} = error ->
            name = Path.basename(entry.path)

            if PlatformPath.equal?(Path.dirname(entry.path), root) == {:ok, true} and
                 Regex.match?(@issue_dir, name) and
                 match?({:ok, _}, read_marker(Path.join(state(root), name <> ".base"))) do
              {:cont, :ok}
            else
              {:halt, error}
            end

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)
    end
  end

  defp disjoint(left, right) do
    with {:ok, false} <- PlatformPath.within?(left, right),
         {:ok, false} <- PlatformPath.within?(right, left) do
      :ok
    else
      {:ok, true} -> {:error, :overlapping_worktree}
      {:error, _reason} = error -> error
    end
  end

  defp bind_root(path, root) do
    case Files.write_new(path, root) do
      {:ok, _} ->
        :ok

      {:error, :eexist} ->
        with {:ok, stored} <- read_marker(path),
             {:ok, true} <- PlatformPath.equal?(root, stored) do
          :ok
        else
          {:ok, false} -> {:error, :workspace_root_mismatch}
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp directory(path) do
    with :ok <- File.mkdir_p(path) do
      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> :ok
        {:ok, _} -> {:error, :unsafe_workspace_path}
        {:error, _reason} = error -> error
      end
    end
  end

  defp empty_or_missing(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(path) do
          {:ok, []} -> :ok
          {:ok, [_ | _]} -> {:error, :occupied_worktree_path}
          {:error, _reason} = error -> error
        end

      {:ok, _} ->
        {:error, :occupied_worktree_path}

      {:error, _reason} = error ->
        error
    end
  end

  defp missing(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, :occupied_worktree_path}
      {:error, _reason} = error -> error
    end
  end

  defp remove_empty_directory(git, path) do
    case removal_io(git, fn -> File.rmdir(path) end) do
      :ok -> :ok
      {:error, :enotempty} -> {:error, :dirty_worktree}
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec remove_marker(Git.t(), String.t()) :: :ok | {:error, term()}
  def remove_marker(git, path) do
    action = fn ->
      with :ok <- Fault.point([:workspace, :before_remove_marker]), do: File.rm(path)
    end

    case removal_io(git, action) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp removal_io(git, action) do
    attempt = fn ->
      if remaining(git) == 0, do: {:error, :timeout}, else: action.()
    end

    if AB.Platform.os_family() == :windows do
      Retry.run(
        attempt,
        [:eacces, :ebusy],
        3,
        10,
        fn delay -> Clock.sleep(git.clock, min(delay, remaining(git))) end,
        fn reason, number, delay ->
          :telemetry.execute(
            [:ab, :workspace, :remove_retry],
            %{attempt: number, delay_ms: delay},
            %{reason: reason}
          )
        end
      )
    else
      attempt.()
    end
  end

  defp remaining(%{deadline: nil, timeout: timeout}), do: timeout
  defp remaining(git), do: Clock.remaining(git.clock, git.deadline)
end
