defmodule AB.Workspace.Checkpoint do
  @moduledoc """
  Zero-commit, `<15ms` git tree checkpoints for instant worktree rollback (#138).

  Uses `git write-tree` (via `AB.Process`, no shell strings) to capture a
  lightweight tree OID without creating temporary commits or touching stash,
  and `git read-tree --reset -u <oid>` to restore the worktree cleanly on
  branch rollback.
  """

  alias AB.Platform.Executable

  @timeout_ms 15_000

  @doc "Captures the current index/worktree tree OID via `git write-tree`."
  @spec capture(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def capture(worktree) when is_binary(worktree) do
    with {:ok, _} <- run_git(worktree, ["add", "-A"]),
         {:ok, out} <- run_git(worktree, ["write-tree"]) do
      oid = String.trim(out)
      if byte_size(oid) >= 40, do: {:ok, oid}, else: {:error, {:invalid_tree_oid, oid}}
    end
  end

  @doc "Restores `worktree` cleanly to a previously captured `tree_oid`."
  @spec restore(Path.t(), String.t()) :: :ok | {:error, term()}
  def restore(worktree, tree_oid) when is_binary(worktree) and is_binary(tree_oid) do
    with {:ok, _} <- run_git(worktree, ["read-tree", "--reset", "-u", tree_oid]),
         {:ok, _} <- run_git(worktree, ["clean", "-fd"]) do
      :ok
    end
  end

  defp run_git(dir, args) do
    with {:ok, exe} <- Executable.resolve("git"),
         {:ok, launch} <- Executable.prepare(exe, ["--no-pager", "-C", dir | args], ""),
         {:ok, job} <-
           AB.Process.start(launch,
             timeout: @timeout_ms,
             format: :bytes,
             max_output_bytes: 65_536
           ) do
      collect(job, [])
    end
  end

  defp collect(job, acc) do
    case AB.Process.next(job, @timeout_ms) do
      {:ok, {:data, chunk}} -> collect(job, [chunk | acc])
      {:ok, {:exit, 0}} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:ok, {:exit, code}} -> {:error, {:git_exit, code}}
      {:error, reason} -> {:error, reason}
    end
  end
end
