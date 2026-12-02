defmodule AB.Workspace.Git do
  @moduledoc false

  require Logger
  alias AB.Observe.{Clock, Fault}
  alias AB.Platform.Executable
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Workspace.Git.{Diagnostic, Parser}

  @max_output 1024 * 1024
  @cleanup_timeout 15_000
  @enforce_keys [:executable, :repo, :clock, :timeout]
  defstruct [:executable, :repo, :clock, :timeout, :hooks, :deadline]

  @type t :: %__MODULE__{
          executable: Executable.t(),
          repo: String.t(),
          clock: Clock.t(),
          timeout: pos_integer(),
          hooks: String.t() | nil,
          deadline: integer() | nil
        }

  @doc false
  @spec repository_key(String.t(), AB.Platform.os_family()) :: String.t()
  def repository_key(repo, os \\ AB.Platform.os_family()) do
    {:ok, key} = PlatformPath.case_key(repo, os)
    key
  end

  @doc false
  @spec run(t(), atom(), [String.t()], keyword()) ::
          {:ok, {non_neg_integer(), binary()}} | {:error, term()}
  def run(git, operation, args, opts \\ []) do
    started = Clock.monotonic_time(git.clock)
    deadline = git.deadline || started + git.timeout

    result =
      if started < deadline,
        do: execute(git, operation, args, opts, deadline),
        else: {:error, :timeout}

    metadata = %{rung: 9, operation: operation, outcome: outcome(result)}

    :telemetry.execute(
      [:ab, :workspace, :git],
      %{duration_ms: Clock.monotonic_time(git.clock) - started},
      metadata
    )

    Logger.debug("Workspace Git command finished", metadata)
    result
  end

  @doc false
  @spec success(t(), atom(), [String.t()], keyword()) :: {:ok, binary()} | {:error, term()}
  def success(git, operation, args, opts \\ []) do
    case run(git, operation, args, opts) do
      {:ok, {0, output}} -> {:ok, output}
      {:ok, {code, output}} -> exit_error(operation, code, output)
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec rev_parse(t(), String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def rev_parse(git, rev, opts \\ []) do
    case run(git, :rev_parse, ["rev-parse", "--verify", "--quiet", "--end-of-options", rev], opts) do
      {:ok, {0, output}} -> Parser.oid(output)
      {:ok, {1, _output}} -> {:error, :ref_not_found}
      {:ok, {code, output}} -> exit_error(:rev_parse, code, output)
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec exit_error(atom(), non_neg_integer(), binary()) ::
          {:error, {:git_exit, atom(), non_neg_integer(), binary()}}
  def exit_error(operation, code, output),
    do: {:error, {:git_exit, operation, code, Diagnostic.excerpt(output)}}

  @doc false
  @spec worktrees(t()) :: {:ok, [Parser.worktree()]} | {:error, term()}
  def worktrees(git) do
    with {:ok, output} <- success(git, :worktree_list, ["worktree", "list", "--porcelain", "-z"]),
         do: Parser.worktrees(output)
  end

  @doc false
  @spec status(t(), String.t()) :: {:ok, :clean | :dirty} | {:error, term()}
  def status(git, path) do
    args = [
      "status",
      "--porcelain=v2",
      "-z",
      "--untracked-files=all",
      "--ignored=matching",
      "--ignore-submodules=none"
    ]

    with {:ok, output} <- success(git, :status, args, dir: path), do: Parser.status(output)
  end

  defp execute(git, operation, args, opts, deadline) do
    dir = Keyword.get(opts, :dir, git.repo)
    protocol = Keyword.get(opts, :protocol, "none")

    settings = [
      "core.hooksPath=#{git.hooks || null_path()}",
      "core.askPass=",
      "core.longpaths=true",
      "core.fsmonitor=false",
      "core.untrackedCache=false",
      "advice.detachedHead=false",
      "gc.auto=0",
      "maintenance.auto=false",
      "credential.helper=",
      "credential.interactive=false",
      "protocol.allow=never",
      "protocol.file.allow=#{if protocol == "file", do: "always", else: "never"}",
      "user.name=Agent Builder",
      "user.email=agent-builder@localhost"
    ]

    prefix = ["--no-pager", "--no-optional-locks", "--no-replace-objects", "-C", dir]
    argv = prefix ++ Enum.flat_map(settings, &["-c", &1]) ++ args

    with :ok <- Fault.point([:workspace, :before_git], %{operation: operation}),
         {:ok, env} <- environment(protocol),
         {:ok, launch} <- Executable.prepare(git.executable, argv, Keyword.get(opts, :input, "")),
         remaining when remaining > 0 <- Clock.remaining(git.clock, deadline),
         {:ok, job} <-
           AB.Process.start(%{launch | env: env},
             env_mode: :clean,
             timeout: remaining,
             format: :bytes,
             max_output_bytes: @max_output
           ) do
      collect(job, git.clock, deadline, [])
    else
      0 -> {:error, :timeout}
      {:error, _reason} = error -> error
    end
  end

  defp collect(job, clock, deadline, chunks) do
    case Clock.remaining(clock, deadline) do
      0 ->
        cancel_and_drain(job)

      remaining ->
        case AB.Process.next(job, remaining) do
          {:ok, {:data, chunk}} ->
            collect(job, clock, deadline, [chunk | chunks])

          {:ok, {:exit, code}} ->
            {:ok, {code, IO.iodata_to_binary(Enum.reverse(chunks))}}

          {:error, reason} when reason in [:receive_timeout, :call_timeout] ->
            cancel_and_drain(job)

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp cancel_and_drain(job) do
    # Cancellation acknowledges the request before the Windows job tree is
    # closed. Keep the repository lock while waiting for the terminal stream.
    clock = Clock.system()
    deadline = Clock.monotonic_time(clock) + @cleanup_timeout
    AB.Process.cancel(job)
    drain(job, clock, deadline)
    {:error, :timeout}
  end

  defp drain(job, clock, deadline) do
    case Clock.remaining(clock, deadline) do
      0 ->
        :ok

      remaining ->
        case AB.Process.next(job, remaining) do
          {:ok, {:data, _chunk}} -> drain(job, clock, deadline)
          _terminal_or_cleanup_deadline -> :ok
        end
    end
  end

  defp environment(protocol) do
    # The process runner can override inherited values. Variables that would
    # need to be unset (such as GIT_DIR and GIT_INDEX_FILE) block launch.
    settings = %{
      "GIT_ALLOW_PROTOCOLS" => if(protocol == "none", do: "", else: protocol),
      "GIT_ATTR_NOSYSTEM" => "1",
      "GIT_ASKPASS" => "",
      "GIT_CONFIG_COUNT" => "0",
      "GIT_CONFIG_GLOBAL" => null_path(),
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_PARAMETERS" => "",
      "GIT_CONFIG_SYSTEM" => null_path(),
      "GIT_EDITOR" => "",
      "GIT_HTTP_PROXY" => "",
      "GIT_HTTPS_PROXY" => "",
      "GIT_OPTIONAL_LOCKS" => "0",
      "GIT_PAGER" => "",
      "GIT_SSH_COMMAND" => "ssh",
      "GIT_TERMINAL_PROMPT" => "0",
      "LC_ALL" => "C"
    }

    settings =
      Enum.reduce(["SSL_CERT_FILE", "SSL_CERT_DIR"], settings, fn key, acc ->
        case System.get_env(key) do
          val when is_binary(val) and val != "" -> Map.put(acc, key, val)
          _ -> acc
        end
      end)

    settings =
      if protocol == "ssh" do
        case System.get_env("SSH_AUTH_SOCK") do
          sock when is_binary(sock) and sock != "" -> Map.put(settings, "SSH_AUTH_SOCK", sock)
          _ -> settings
        end
      else
        settings
      end

    unexpected? =
      Enum.any?(System.get_env(), fn {key, _value} ->
        key = if AB.Platform.os_family() == :windows, do: String.upcase(key), else: key
        String.starts_with?(key, "GIT_") and not Map.has_key?(settings, key)
      end)

    if unexpected?, do: {:error, :unsafe_git_environment}, else: {:ok, Map.to_list(settings)}
  end

  defp null_path, do: if(AB.Platform.os_family() == :windows, do: "NUL", else: "/dev/null")

  defp outcome({:ok, {0, _}}), do: :ok
  defp outcome({:ok, {_code, _}}), do: :git_exit
  defp outcome({:error, reason}) when is_atom(reason), do: reason
  defp outcome({:error, _reason}), do: :error
end
