defmodule AB.Workspace do
  @moduledoc """
  Private Git worktrees and journaled, verified publication.

  Use one owner-controlled workspace root per repository. The root must be
  outside every checkout and Git's common directory. Only this app should
  manage its state and issue paths. Serialize operations with external Git
  clients that can change the same worktree, index, or checkout associations.

  Worktrees are detached at an exact base. Stage the intended files in the
  issue worktree before making a candidate. The candidate records that index
  snapshot as a child of the base and leaves the index and checkout in place.
  Supply the journal and a fresh effect ID for each operation. After a crash
  or an unconfirmed publish, reopen the journal and reconcile with
  check_effect/3 before continuing the run.
  """

  require Logger

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.EffectIntent
  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Workspace.{Effects, Git, Receipt, Worktrees}
  alias AB.Workspace.Git.Parser

  @enforce_keys [:git, :root]
  defstruct [:git, :root, lock_wait_ms: 0]

  @opaque t :: %__MODULE__{git: Git.t(), root: String.t(), lock_wait_ms: non_neg_integer()}
  @type worktree :: Worktrees.tree()
  @type target :: {:local, String.t()} | {:remote, String.t(), String.t()}
  @type options :: [clock: Clock.t(), timeout: 1..60_000, lock_wait_ms: 0..60_000]

  @doc """
  Opens a workspace for a repository or one of its linked worktrees.

  The first open binds the supplied root to the Git repository. The timeout
  defaults to 30 seconds. Removal shares that budget across its commands.
  Other operations use it per Git command.
  """
  @spec open(String.t(), String.t(), options()) :: {:ok, t()} | {:error, term()}
  def open(repo, root, opts \\ []) do
    with true <- Keyword.keyword?(opts) || {:error, :invalid_options},
         {:ok, opts} <-
           Keyword.validate(opts, timeout: 30_000, clock: Clock.system(), lock_wait_ms: 0),
         timeout when timeout in 1..60_000 <- opts[:timeout],
         lock_wait_ms when is_integer(lock_wait_ms) and lock_wait_ms in 0..60_000 <-
           opts[:lock_wait_ms],
         {clock_module, _state} = clock when is_atom(clock_module) <- opts[:clock],
         {:ok, repo} <- PlatformPath.normalize(repo),
         {:ok, root} <- PlatformPath.normalize(root),
         {:ok, %Executable{kind: :native} = executable} <- Executable.resolve("git"),
         git = %Git{executable: executable, repo: repo, clock: clock, timeout: timeout},
         {:ok, output} <-
           Git.success(git, :common_dir, [
             "rev-parse",
             "--path-format=absolute",
             "--git-common-dir"
           ]),
         {:ok, common} <- PlatformPath.normalize(Parser.chomp(output)) do
      git = %{git | repo: common}

      locked(git, :open, lock_wait_ms, fn ->
        with {:ok, git} <- Worktrees.configure(git, common, root) do
          {:ok, %__MODULE__{git: git, root: root, lock_wait_ms: lock_wait_ms}}
        end
      end)
    else
      {:error, _reason} = error -> error
      {:ok, %Executable{kind: :batch}} -> {:error, :unsupported_git_executable}
      _ -> {:error, :invalid_options}
    end
  end

  @doc "Creates or safely finishes the issue's private worktree at its pinned base."
  @spec create(t(), String.t(), String.t()) :: {:ok, worktree()} | {:error, term()}
  def create(%__MODULE__{git: git, root: root, lock_wait_ms: wait}, issue, base),
    do: locked(git, :create, wait, fn -> Worktrees.create(git, root, issue, base) end)

  @doc "Looks up a completed worktree and confirms that its detached head remains at its base."
  @spec lookup(t(), String.t()) :: {:ok, worktree()} | {:error, term()}
  def lookup(%__MODULE__{git: git, root: root, lock_wait_ms: wait}, issue),
    do: locked(git, :lookup, wait, fn -> Worktrees.lookup(git, root, issue) end)

  @doc "Returns the deterministic filesystem path for an issue worktree without validating HEAD."
  @spec worktree_path(t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  # Pure path derivation from root and issue ID; no repository lock is needed.
  def worktree_path(%__MODULE__{root: root}, issue), do: Worktrees.issue_path(root, issue)

  @doc """
  Removes a clean private worktree. An already removed worktree is a success.

  Removal returns `{:error, :timeout}` if its Git budget runs out. If a
  command is still in flight, cancellation has a separate bounded cleanup
  wait. A retry checks the worktree and Git registration again.
  """
  @spec remove(t(), String.t()) :: {:ok, :removed} | {:error, term()}
  def remove(%__MODULE__{git: git, root: root, lock_wait_ms: wait}, issue),
    do: locked(git, :remove, wait, fn -> Worktrees.remove(git, root, issue) end)

  @doc "Records a durable intent and creates an immutable candidate from the staged index."
  @spec make_candidate(t(), String.t(), Journal.t(), ID.t()) ::
          {:ok, String.t()} | {:error, term()}
  def make_candidate(%__MODULE__{git: git, root: root, lock_wait_ms: wait}, issue, journal, id) do
    locked(git, :candidate, wait, fn ->
      with {:ok, tree} <- Worktrees.lookup(git, root, issue),
           do: Effects.candidate(git, tree, journal, id)
    end)
  end

  @doc "Reads the candidate commit anchored for an effect ID, including after reconciliation."
  @spec candidate_commit(t(), ID.t()) :: {:ok, String.t()} | {:error, term()}
  def candidate_commit(%__MODULE__{git: git}, id), do: Effects.candidate_commit(git, id)

  @doc """
  Publishes a verified candidate to a full branch ref, conditional on the
  exact expected commit. Use an un-checked-out local branch, or provide a
  remote HTTPS or SSH URL without embedded credentials, or an absolute
  filesystem path. A remote endpoint must permit Git pushes to the target
  branch. An uncertain result leaves the intent for read-only reconciliation.
  """
  @spec publish(t(), target(), String.t(), String.t(), Receipt.t(), Journal.t(), ID.t()) ::
          {:ok, String.t()} | {:error, term()}
  def publish(
        %__MODULE__{git: git, lock_wait_ms: wait},
        target,
        expected,
        commit,
        receipt,
        journal,
        id
      ) do
    locked(git, :publish, wait, fn ->
      Effects.publish(git, target, expected, commit, receipt, journal, id)
    end)
  end

  @doc """
  Checks an unresolved workspace effect for AB.Journal.reconcile/3.

  Supply the remote endpoints that the run used. The journal stores
  fingerprints and commit IDs so it can match endpoints without storing
  URLs. A matching ref proves the desired state. Missing, changed, or
  unavailable refs remain unknown and are held by the journal.
  """
  @spec check_effect(t(), EffectIntent.t(), [String.t()]) :: :succeeded | :unknown
  def check_effect(%__MODULE__{git: git}, intent, remotes \\ []),
    do: Effects.check(git, intent, remotes)

  defp locked(git, operation, lock_wait_ms, fun) do
    started = Clock.monotonic_time(git.clock)
    deadline = started + lock_wait_ms
    result = with_lock(git.repo, git.clock, deadline, fun)
    metadata = %{rung: 9, operation: operation, outcome: elem(result, 0)}

    :telemetry.execute(
      [:ab, :workspace, :operation],
      %{duration_ms: Clock.monotonic_time(git.clock) - started},
      metadata
    )

    Logger.debug("Workspace operation finished", metadata)
    result
  end

  defp with_lock(common, clock, deadline, fun) do
    key = Git.repository_key(common)

    case Registry.register(AB.Workspace.Registry, key, nil) do
      {:ok, _} ->
        try do
          fun.()
        after
          Registry.unregister(AB.Workspace.Registry, key)
        end

      {:error, {:already_registered, holder_pid}} ->
        remaining = Clock.remaining(clock, deadline)

        if remaining > 0 and is_pid(holder_pid) and holder_pid != self() do
          ref = Process.monitor(holder_pid)
          wait_ms = min(remaining, 25)

          receive do
            {:DOWN, ^ref, :process, ^holder_pid, _reason} -> :ok
          after
            wait_ms -> Process.demonitor(ref, [:flush])
          end

          with_lock(common, clock, deadline, fun)
        else
          {:error, :workspace_busy}
        end
    end
  end
end
