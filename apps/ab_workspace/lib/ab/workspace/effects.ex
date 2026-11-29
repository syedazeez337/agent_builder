defmodule AB.Workspace.Effects do
  @moduledoc false

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome}
  alias AB.Observe.Fault
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Workspace.{Git, Receipt}
  alias AB.Workspace.Git.Parser

  @candidate "workspace.candidate"
  @publish "workspace.publish"
  @candidates "refs/ab-workspace/candidates"
  @journal_timeout 5_000

  @type target :: {:local, String.t()} | {:remote, String.t(), String.t()}

  @spec candidate(Git.t(), AB.Workspace.Worktrees.tree(), Journal.t(), ID.t()) ::
          {:ok, binary()} | {:error, term()}
  def candidate(git, tree, journal, id) do
    with :ok <- validate_id(id),
         :ok <- intent(git, journal, id, @candidate, %{"base" => tree.base}),
         {:ok, commit} <- snapshot(git, tree, journal, id),
         args = [
           "update-ref",
           "--no-deref",
           anchor(id),
           commit,
           String.duplicate("0", byte_size(commit))
         ],
         {:ok, _} <- Git.success(git, :anchor_candidate, args),
         :ok <- Fault.point([:workspace, :after_candidate]),
         :ok <- outcome(journal, id, :succeeded, %{"commit" => commit}) do
      {:ok, commit}
    end
  end

  defp snapshot(git, tree, journal, id) do
    with {:ok, staged} <- command_oid(git, :write_tree, ["write-tree"], dir: tree.path) do
      command_oid(git, :commit_tree, ["commit-tree", staged, "-p", tree.base, "--no-gpg-sign"],
        input: "Workspace candidate\n"
      )
    end
    |> case do
      {:ok, _commit} = result ->
        result

      {:error, _reason} = error ->
        with :ok <- outcome(journal, id, :failed, %{"reason" => "snapshot_failed"}), do: error
    end
  end

  @spec candidate_commit(Git.t(), ID.t()) :: {:ok, binary()} | {:error, term()}
  def candidate_commit(git, id) do
    with :ok <- validate_id(id), do: Git.rev_parse(git, anchor(id))
  end

  @spec publish(Git.t(), target(), binary(), binary(), Receipt.t(), Journal.t(), ID.t()) ::
          {:ok, binary()} | {:error, term()}
  def publish(git, target, old, commit, receipt, journal, id) do
    with :ok <- validate_id(id),
         :ok <- Receipt.validate(receipt, commit),
         true <-
           (Parser.oid?(old) and byte_size(old) == byte_size(commit)) ||
             {:error, :invalid_expected_commit},
         {:ok, target} <- validate_target(target),
         :ok <- known_candidate(git, commit),
         :ok <- writable(git, target),
         :ok <- expected(git, target, old),
         :ok <- intent(git, journal, id, @publish, publish_arguments(target, old, commit)),
         :ok <- Fault.point([:workspace, :before_publish]) do
      publish_outcome(dispatch(git, target, old, commit), journal, id, commit)
    end
  end

  @spec check(Git.t(), EffectIntent.t(), [String.t()]) :: :succeeded | :unknown
  def check(git, %EffectIntent{operation: @candidate, id: id, arguments: args}, _remotes) do
    with %{"repository" => repository, "base" => base} <- args,
         true <- same_repository?(git, repository) and Parser.oid?(base),
         {:ok, commit} <- candidate_commit(git, id),
         {:ok, ^base} <- Git.rev_parse(git, commit <> "^") do
      :succeeded
    else
      _ -> :unknown
    end
  end

  def check(git, %EffectIntent{operation: @publish, arguments: args}, remotes) do
    with %{"repository" => repository, "commit" => commit} <- args,
         true <- same_repository?(git, repository) and Parser.oid?(commit),
         {:ok, target} <- recovery_target(args, remotes),
         {:ok, ^commit} <- read_target(git, target) do
      :succeeded
    else
      _ -> :unknown
    end
  end

  def check(_git, _intent, _remotes), do: :unknown

  defp publish_outcome(:ok, journal, id, commit) do
    with :ok <- Fault.point([:workspace, :after_publish]),
         :ok <- outcome(journal, id, :succeeded, %{"commit" => commit}) do
      {:ok, commit}
    end
  end

  defp publish_outcome({:error, :branch_moved} = error, journal, id, _commit) do
    with :ok <- outcome(journal, id, :failed, %{"reason" => "branch_moved"}), do: error
  end

  defp publish_outcome({:error, reason}, _journal, _id, _commit),
    do: {:error, {:publish_unconfirmed, reason}}

  defp dispatch(git, {:local, ref} = target, old, commit) do
    args = ["update-ref", "--no-deref", ref, commit, old]

    case Git.success(git, :update_ref, args) do
      {:ok, _} ->
        :ok

      {:error, {:git_exit, :update_ref, _, _}} = error ->
        case read_target(git, target) do
          {:ok, current} when current != old -> {:error, :branch_moved}
          {:error, :ref_not_found} -> {:error, :branch_moved}
          _ -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp dispatch(git, {:remote, _, _, _} = target, old, commit) when old == commit,
    do: expected(git, target, old)

  defp dispatch(git, {:remote, remote, ref, protocol}, old, commit) do
    args = [
      "push",
      "--porcelain",
      "--no-verify",
      "--no-follow-tags",
      "--recurse-submodules=no",
      "--force-with-lease=#{ref}:#{old}",
      "--",
      remote,
      "#{commit}:#{ref}"
    ]

    case Git.run(git, :push, args, protocol: protocol) do
      {:ok, {code, output}} -> push_result(code, output, ref)
      {:error, _reason} = error -> error
    end
  end

  defp push_result(code, output, ref) do
    status =
      output
      |> :binary.split("\n", [:global])
      |> Enum.find_value(fn line ->
        case :binary.split(Parser.chomp(line <> "\n"), "\t", [:global]) do
          [<<flag>>, spec, summary] ->
            case :binary.split(spec, ":") do
              [_, ^ref] -> {flag, summary}
              _ -> nil
            end

          _ ->
            nil
        end
      end)

    case {code, status} do
      {0, {flag, _}} when flag in [?\s, ?+] -> :ok
      {0, {?=, _}} -> {:error, :branch_moved}
      {_, {?!, "[rejected] (stale info)"}} -> {:error, :branch_moved}
      {0, _} -> {:error, :invalid_git_output}
      {_, _} -> Git.exit_error(:push, code, output)
    end
  end

  defp writable(git, {:remote, remote, ref, "file"}) do
    remote_git = %{git | repo: remote}

    with {:ok, output} <-
           Git.success(remote_git, :remote_bare, ["rev-parse", "--is-bare-repository"]),
         true <- Parser.chomp(output) == "true" || {:error, :remote_requires_bare_repository},
         :ok <- branch_available(remote_git, ref) do
      :ok
    end
  end

  defp writable(_git, {:remote, _, _, _}), do: :ok

  defp writable(git, {:local, ref}) do
    with :ok <- branch_available(git, ref) do
      case Git.run(git, :symbolic_ref, ["symbolic-ref", "--quiet", "--no-recurse", ref]) do
        {:ok, {1, _}} -> :ok
        {:ok, {0, _}} -> {:error, :symbolic_publish_ref}
        {:ok, {code, output}} -> Git.exit_error(:symbolic_ref, code, output)
        {:error, _reason} = error -> error
      end
    end
  end

  defp branch_available(git, ref) do
    with {:ok, worktrees} <- Git.worktrees(git) do
      if Enum.any?(worktrees, &same_ref?(&1.branch, ref)),
        do: {:error, :branch_checked_out},
        else: :ok
    end
  end

  defp same_ref?(nil, _ref), do: false

  defp same_ref?(left, right) do
    if AB.Platform.case_sensitive_paths?(),
      do: left == right,
      else: String.valid?(left) and :string.casefold(left) == :string.casefold(right)
  end

  defp expected(git, target, old) do
    case read_target(git, target) do
      {:ok, ^old} -> :ok
      {:ok, _changed} -> {:error, :branch_moved}
      {:error, :ref_not_found} -> {:error, :branch_moved}
      {:error, _reason} = error -> error
    end
  end

  defp read_target(git, {:local, ref}), do: Git.rev_parse(git, ref)

  defp read_target(git, {:remote, remote, ref, protocol}) do
    with :ok <- direct_remote_config(git),
         do: read_remote(git, remote, ref, protocol)
  end

  # pushInsteadOf can send a write to a repository that ls-remote did not read.
  defp direct_remote_config(git) do
    args = ["config", "--name-only", "--get-regexp", "^url\\..*\\.(insteadof|pushinsteadof)$"]

    case Git.run(git, :remote_config, args) do
      {:ok, {1, ""}} -> :ok
      {:ok, {0, _}} -> {:error, :remote_url_rewrite}
      {:ok, {code, output}} -> Git.exit_error(:remote_config, code, output)
      {:error, _reason} = error -> error
    end
  end

  defp read_remote(git, remote, ref, protocol) do
    args = ["ls-remote", "--refs", "--exit-code", "--", remote, ref]

    case Git.run(git, :ls_remote, args, protocol: protocol) do
      {:ok, {0, output}} ->
        with [oid, ^ref] <- :binary.split(Parser.chomp(output), "\t"),
             true <- Parser.oid?(oid) do
          {:ok, oid}
        else
          _ -> {:error, :invalid_git_output}
        end

      {:ok, {2, _}} ->
        {:error, :ref_not_found}

      {:ok, {code, output}} ->
        Git.exit_error(:ls_remote, code, output)

      {:error, _reason} = error ->
        error
    end
  end

  defp known_candidate(git, commit) do
    args = [
      "for-each-ref",
      "--count=1",
      "--format=%(objectname)",
      "--points-at=#{commit}",
      @candidates
    ]

    case Git.success(git, :candidate_lookup, args) do
      {:ok, ""} ->
        {:error, :unknown_candidate}

      {:ok, output} ->
        case Parser.oid(output) do
          {:ok, ^commit} -> :ok
          _ -> {:error, :invalid_git_output}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp command_oid(git, operation, args, opts) do
    with {:ok, output} <- Git.success(git, operation, args, opts), do: Parser.oid(output)
  end

  defp intent(git, journal, id, operation, arguments) do
    entry = %EffectIntent{
      id: id,
      operation: operation,
      arguments: Map.put(arguments, "repository", repo_id(git))
    }

    with {:ok, _} <- Journal.record_intent(journal, entry, @journal_timeout),
         {:ok, _} <- Journal.sync(journal, @journal_timeout) do
      :ok
    end
  end

  defp outcome(journal, id, status, details) do
    entry = %EffectOutcome{intent_id: id, status: status, details: details}

    with {:ok, _} <- Journal.record_outcome(journal, entry, @journal_timeout),
         {:ok, _} <- Journal.sync(journal, @journal_timeout) do
      :ok
    end
  end

  defp publish_arguments({:local, ref}, old, commit),
    do: %{"target" => "local", "ref" => ref, "expected" => old, "commit" => commit}

  defp publish_arguments({:remote, remote, ref, _protocol}, old, commit),
    do: %{
      "target" => "remote",
      "remote" => digest(remote),
      "ref" => ref,
      "expected" => old,
      "commit" => commit
    }

  defp recovery_target(%{"target" => "local", "ref" => ref}, _remotes),
    do: validate_target({:local, ref})

  defp recovery_target(%{"target" => "remote", "remote" => fingerprint, "ref" => ref}, remotes)
       when length(remotes) <= 32 do
    Enum.find_value(remotes, {:error, :unknown_remote}, fn remote ->
      with {:ok, {:remote, normalized, _, _} = target} <- validate_target({:remote, remote, ref}),
           true <- digest(normalized) == fingerprint do
        {:ok, target}
      else
        _ -> nil
      end
    end)
  end

  defp recovery_target(_args, _remotes), do: {:error, :invalid_target}

  defp validate_target({:local, ref}) do
    if valid_ref?(ref), do: {:ok, {:local, ref}}, else: {:error, :invalid_publish_ref}
  end

  defp validate_target({:remote, remote, ref}) do
    with true <- valid_ref?(ref) || {:error, :invalid_publish_ref},
         {:ok, remote, protocol} <- remote_protocol(remote) do
      {:ok, {:remote, remote, ref, protocol}}
    end
  end

  defp validate_target(_target), do: {:error, :invalid_target}

  defp valid_ref?("refs/heads/" <> branch) when byte_size(branch) in 1..512 do
    Regex.match?(~r/\A[A-Za-z0-9._\/-]+\z/, branch) and
      not String.contains?(branch, "..") and
      Enum.all?(String.split(branch, "/"), fn segment ->
        segment != "" and not String.starts_with?(segment, ".") and
          not String.ends_with?(segment, [".", ".lock"])
      end)
  end

  defp valid_ref?(_ref), do: false

  defp remote_protocol(remote) when is_binary(remote) and byte_size(remote) in 1..8192 do
    with true <- String.valid?(remote) and not String.contains?(remote, [<<0>>, "\r", "\n"]) do
      case URI.new(remote) do
        {:ok,
         %URI{
           scheme: scheme,
           host: host,
           userinfo: user,
           port: port,
           path: path,
           query: nil,
           fragment: nil
         }}
        when scheme in ["https", "ssh"] and is_binary(host) and host != "" and
               is_binary(path) and path != "" and (is_nil(port) or port in 1..65_535) ->
          if is_nil(user) or (scheme == "ssh" and Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, user)),
            do: {:ok, remote, scheme},
            else: {:error, :invalid_remote}

        _ ->
          absolute_remote(remote)
      end
    else
      false -> {:error, :invalid_remote}
    end
  end

  defp remote_protocol(_remote), do: {:error, :invalid_remote}

  defp absolute_remote(remote) do
    with :absolute <- Path.type(remote),
         {:ok, normalized} <- PlatformPath.normalize(remote),
         false <- String.contains?(normalized, "://") do
      {:ok, normalized, "file"}
    else
      _ -> {:error, :invalid_remote}
    end
  end

  defp validate_id(id), do: if(ID.valid?(id), do: :ok, else: {:error, :invalid_effect_id})
  defp anchor(id), do: "#{@candidates}/#{id}"

  defp repo_id(git), do: git.repo |> Git.repository_key() |> digest()

  defp same_repository?(git, fingerprint) do
    # Earlier macOS intents used the spelling returned by Git directly.
    repo_id(git) == fingerprint or
      (AB.Platform.os_family() == :macos and digest(:string.casefold(git.repo)) == fingerprint)
  end

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
