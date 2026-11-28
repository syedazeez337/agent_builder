defmodule AB.WorkspaceTest do
  use ExUnit.Case, async: false

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{Disk, Run}
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Fault
  alias AB.Workspace
  alias AB.Workspace.Receipt

  @publish "refs/heads/delivery"
  @crash_timeout 20_000
  @reconcile_timeout 15_000
  @fixture_timeout 10_000

  case AB.Platform.Executable.resolve("git") do
    {:error, :enoent} -> @moduletag skip: "Git is unavailable on PATH"
    _ -> :ok
  end

  setup %{tmp_dir: tmp} = tags do
    repo = Path.join(tmp, "repo")
    other = Path.join(tmp, "other")
    remote = Path.join(tmp, "remote.git")

    root = Path.join(tmp, "w space")

    log = Path.join(tmp, "journal")
    tasks = start_supervised!(Task.Supervisor)

    git(tasks, tmp, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, "file"), "base\r\n")
    File.write!(Path.join(repo, "second"), "original\n")
    git(tasks, repo, ["add", "file", "second"])
    git(tasks, repo, ["commit", "-qm", "base"])
    base = git(tasks, repo, ["rev-parse", "HEAD"])
    if tags[:other_worktree], do: git(tasks, repo, ["worktree", "add", "--detach", other, base])

    if tags[:publish] do
      git(tasks, repo, ["branch", "delivery", base])
      git(tasks, tmp, ["init", "--bare", "-q", remote])
      git(tasks, repo, ["push", remote, "#{base}:#{@publish}"])
    end

    run = %Run{id: ID.new!(), created_at_ms: 1}
    journal = if tags[:publish] || tags[:candidate], do: open_journal(log, run)

    opts =
      if timeout = tags[:manual_clock] do
        [clock: TestClock.clock(start_supervised!(TestClock)), timeout: timeout]
      else
        []
      end

    workspace =
      unless tags[:manual_open] do
        assert {:ok, workspace} = Workspace.open(repo, root, opts)
        workspace
      end

    %{
      repo: repo,
      other: other,
      remote: remote,
      root: root,
      journal: journal,
      log: log,
      run: run,
      workspace: workspace,
      clock: opts[:clock],
      base: base,
      tasks: tasks
    }
  end

  @tag :tmp_dir
  @tag :manual_open
  test "opens an owner-controlled root through a symlinked ancestor", s do
    parent = Path.dirname(s.root)
    real = Path.join(parent, "real")
    link = Path.join(parent, "link")
    File.mkdir!(real)

    case File.ln_s(real, link) do
      :ok ->
        assert {:ok, _} = Workspace.open(s.repo, Path.join(link, "workspace"))
        assert File.dir?(Path.join([real, "workspace", ".state"]))

      {:error, reason} ->
        assert AB.Platform.os_family() == :windows and
                 reason in [:eacces, :eperm, :enotsup, :enosys]

        IO.puts("Skipping symlinked ancestor check: symlink creation unavailable (#{reason})")
    end
  end

  @tag :tmp_dir
  @tag :publish
  @tag :other_worktree
  test "candidates and publishes preserve other edits", s do
    File.write!(Path.join(s.repo, "file"), "main local\r\n")
    File.write!(Path.join(s.other, "file"), "other local\r\n")
    File.write!(Path.join(s.other, "untracked"), "preserve")
    assert {:ok, worktree} = Workspace.create(s.workspace, "issue-1", s.base)

    first = candidate(s, worktree, "first")
    second = candidate(s, worktree, "second")
    refute first == second
    assert git(s.tasks, worktree.path, ["show", "#{first}:file"]) == "first"
    assert git(s.tasks, worktree.path, ["rev-parse", "HEAD"]) == s.base

    assert {:error, :receipt_commit_mismatch} =
             Workspace.publish(
               s.workspace,
               {:local, @publish},
               s.base,
               second,
               receipt(first),
               s.journal,
               ID.new!()
             )

    assert {:ok, ^second} =
             Workspace.publish(
               s.workspace,
               {:local, @publish},
               s.base,
               second,
               receipt(second),
               s.journal,
               ID.new!()
             )

    assert {:ok, ^second} =
             Workspace.publish(
               s.workspace,
               {:remote, s.remote, @publish},
               s.base,
               second,
               receipt(second),
               s.journal,
               ID.new!()
             )

    assert git(s.tasks, s.repo, ["rev-parse", @publish]) == second
    assert git(s.tasks, s.remote, ["rev-parse", @publish]) == second

    git(s.tasks, worktree.path, ["restore", "--staged", "--worktree", "file"])
    assert {:ok, :removed} = Workspace.remove(s.workspace, worktree.issue)
    assert File.read!(Path.join(s.repo, "file")) == "main local\r\n"
    assert File.read!(Path.join(s.other, "file")) == "other local\r\n"
    assert File.read!(Path.join(s.other, "untracked")) == "preserve"
  end

  @tag :tmp_dir
  @tag :candidate
  @tag :other_worktree
  test "validates the workspace pin and refuses checked-out targets", s do
    {:ok, worktree} = Workspace.create(s.workspace, "validation", s.base)
    assert {:ok, ^worktree} = Workspace.create(s.workspace, worktree.issue, s.base)
    assert {:ok, ^worktree} = Workspace.lookup(s.workspace, worktree.issue)
    assert {:error, :overlapping_worktree} = Workspace.open(s.repo, Path.join(s.other, "inside"))
    commit = candidate(s, worktree, "candidate")
    assert {:error, :base_mismatch} = Workspace.create(s.workspace, worktree.issue, commit)

    assert {:error, :remote_requires_bare_repository} =
             Workspace.publish(
               s.workspace,
               {:remote, s.repo, @publish},
               s.base,
               commit,
               receipt(commit),
               s.journal,
               ID.new!()
             )

    assert {:error, :branch_checked_out} =
             Workspace.publish(
               s.workspace,
               {:local, "refs/heads/main"},
               s.base,
               commit,
               receipt(commit),
               s.journal,
               ID.new!()
             )
  end

  @tag :tmp_dir
  test "remove preserves edits and resumes after the Git child exits", s do
    {:ok, worktree} = Workspace.create(s.workspace, "remove", s.base)
    file = Path.join(worktree.path, "file")
    File.write!(file, "local edit")
    assert {:error, :dirty_worktree} = Workspace.remove(s.workspace, worktree.issue)
    assert File.read!(file) == "local edit"
    File.write!(file, "base\r\n")
    File.write!(Path.join([s.repo, ".git", "info", "exclude"]), "ignored\n")
    File.write!(Path.join(worktree.path, "ignored"), "preserve")

    assert {:error, :dirty_worktree} = Workspace.remove(s.workspace, worktree.issue)
    assert File.read!(Path.join(worktree.path, "ignored")) == "preserve"
    File.rm!(Path.join(worktree.path, "ignored"))

    inject([:workspace, :after_remove], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.remove(s.workspace, worktree.issue) end)
    refute File.exists?(worktree.path)
    assert {:ok, :removed} = Workspace.remove(s.workspace, worktree.issue)
    assert {:ok, :removed} = Workspace.remove(s.workspace, worktree.issue)
    assert {:error, :not_found} = Workspace.lookup(s.workspace, worktree.issue)
  end

  @tag :tmp_dir
  @tag manual_clock: 20_000
  test "remove shares a deadline across its Git commands", s do
    {:ok, worktree} = Workspace.create(s.workspace, "deadline", s.base)

    inject(
      [:workspace, :before_git],
      {:apply, fn _ -> TestClock.advance(s.clock, 7_000) end},
      times: 3
    )

    assert {:error, :timeout} = Workspace.remove(s.workspace, worktree.issue)
    assert File.read!(Path.join(worktree.path, "file")) == "base\r\n"
    assert {:ok, ^worktree} = Workspace.lookup(s.workspace, worktree.issue)
  end

  @tag :tmp_dir
  @tag :publish
  test "both CAS mechanisms reject a branch move", s do
    {:ok, worktree} = Workspace.create(s.workspace, "issue-2", s.base)
    moved = candidate(s, worktree, "other candidate")
    desired = candidate(s, worktree, "desired")
    expected = s.base

    for {target, git_dir} <- [
          {{:local, @publish}, s.repo},
          {{:remote, s.remote, @publish}, s.remote}
        ] do
      if git_dir == s.remote do
        git(s.tasks, s.repo, ["push", s.remote, "#{moved}:refs/heads/available"])
      end

      inject(
        [:workspace, :before_publish],
        {:apply,
         fn _ ->
           git(s.tasks, git_dir, ["update-ref", @publish, moved, expected])
           :ok
         end},
        times: 1
      )

      assert {:error, :branch_moved} =
               Workspace.publish(
                 s.workspace,
                 target,
                 expected,
                 desired,
                 receipt(desired),
                 s.journal,
                 ID.new!()
               )

      assert git(s.tasks, git_dir, ["rev-parse", @publish]) == moved
    end
  end

  @tag :tmp_dir
  @tag :publish
  test "reopened journal reconciles dead publishers", s do
    {:ok, worktree} = Workspace.create(s.workspace, "issue-3", s.base)
    desired = candidate(s, worktree, "desired")

    targets = [{:local, @publish}, {:remote, s.remote, @publish}]

    journal =
      Enum.reduce(targets, s.journal, fn target, journal ->
        id = ID.new!()
        inject([:workspace, :after_publish], :kill, times: 1)

        crash(s.tasks, fn ->
          Workspace.publish(s.workspace, target, s.base, desired, receipt(desired), journal, id)
        end)

        assert {:ok, [{_, %{id: ^id}}]} = Journal.list_unresolved(journal, 1, 128, 5_000)
        assert {:ok, :closed} = Journal.close(journal, 5_000)
        reopened = open_journal(s.log, s.run)

        ref =
          inject([:workspace, :before_git], {:error, :unexpected_dispatch},
            when: &(&1.operation in [:update_ref, :push])
          )

        assert {:ok, _} =
                 Journal.reconcile(
                   reopened,
                   &Workspace.check_effect(s.workspace, &1, [s.remote]),
                   @reconcile_timeout
                 )

        assert Fault.hits(ref) == 0
        Fault.clear(ref)
        assert {:ok, []} = Journal.list_unresolved(reopened, 1, 128, 5_000)
        assert {:ok, []} = Journal.list_operator_holds(reopened, 1, 128, 5_000)
        assert {:ok, records} = Journal.read(reopened, 1, 128, 5_000)

        assert Enum.any?(
                 records,
                 &match?(
                   %{payload: %Journal.EffectOutcome{intent_id: ^id, status: :succeeded}},
                   &1
                 )
               )

        reopened
      end)

    assert {:ok, :closed} = Journal.close(journal, 5_000)
  end

  @tag :tmp_dir
  test "checkout resumes after registration or checkout crashes", s do
    inject([:workspace, :after_register], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.create(s.workspace, "interrupted", s.base) end)
    assert {:error, :incomplete_worktree} = Workspace.lookup(s.workspace, "interrupted")

    git(s.tasks, s.repo, [
      "worktree",
      "lock",
      "--reason",
      "initializing",
      issue_path(s.root, "interrupted")
    ])

    assert {:ok, worktree} = Workspace.create(s.workspace, "interrupted", s.base)
    assert File.read!(Path.join(worktree.path, "file")) =~ "base"

    inject([:workspace, :after_checkout], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.create(s.workspace, "after-checkout", s.base) end)
    assert {:ok, ready} = Workspace.create(s.workspace, "after-checkout", s.base)
    assert File.read!(Path.join(ready.path, "file")) =~ "base"
  end

  @tag :tmp_dir
  test "checkout resumes without overwriting edits", s do
    inject([:workspace, :after_index], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.create(s.workspace, "partial", s.base) end)
    partial = issue_path(s.root, "partial")
    File.write!(Path.join(partial, "file"), "base\r\n")
    assert {:ok, %{path: ^partial}} = Workspace.create(s.workspace, "partial", s.base)
    assert File.read!(Path.join(partial, "second")) == "original\n"

    inject([:workspace, :after_index], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.create(s.workspace, "edited", s.base) end)
    edited = issue_path(s.root, "edited")
    File.write!(Path.join(edited, "file"), "preserve this edit")
    assert {:error, :dirty_worktree} = Workspace.create(s.workspace, "edited", s.base)
    assert {:error, :dirty_worktree} = Workspace.remove(s.workspace, "edited")
    assert File.read!(Path.join(edited, "file")) == "preserve this edit"
  end

  @tag :tmp_dir
  test "checkout can be retried after a sharing error", s do
    inject([:workspace, :before_git], {:error, :ebusy},
      times: 1,
      when: &(&1.operation == :checkout_index)
    )

    assert {:error, :ebusy} = Workspace.create(s.workspace, "locked", s.base)
    assert {:ok, _} = Workspace.create(s.workspace, "locked", s.base)
  end

  @tag :tmp_dir
  test "concurrent worktree writers receive backpressure", s do
    test = self()

    inject(
      [:workspace, :after_register],
      {:apply,
       fn _ ->
         send(test, {:registered, self()})

         receive do
           :resume -> :ok
         after
           5_000 -> {:error, :test_timeout}
         end
       end},
      times: 1
    )

    task =
      Task.Supervisor.async_nolink(s.tasks, fn ->
        Workspace.create(s.workspace, "concurrent", s.base)
      end)

    assert_receive {:registered, pid}, 10_000
    assert {:error, :workspace_busy} = Workspace.create(s.workspace, "concurrent", s.base)
    send(pid, :resume)
    assert {:ok, tree} = Task.await(task, 15_000)
    assert {:ok, ^tree} = Workspace.lookup(s.workspace, "concurrent")
  end

  @tag :tmp_dir
  @tag :candidate
  test "candidate remains readable after a crash", s do
    {:ok, worktree} = Workspace.create(s.workspace, "candidate", s.base)
    File.write!(Path.join(worktree.path, "file"), "snapshot\n")
    git(s.tasks, worktree.path, ["add", "file"])
    id = ID.new!()
    inject([:workspace, :after_candidate], :kill, times: 1)
    crash(s.tasks, fn -> Workspace.make_candidate(s.workspace, worktree.issue, s.journal, id) end)

    assert {:ok, hash} = Workspace.candidate_commit(s.workspace, id)
    assert git(s.tasks, worktree.path, ["show", "#{hash}:file"]) == "snapshot"

    assert {:error, :duplicate_intent} =
             Workspace.make_candidate(s.workspace, worktree.issue, s.journal, id)

    assert {:ok, _} =
             Journal.reconcile(
               s.journal,
               &Workspace.check_effect(s.workspace, &1),
               @reconcile_timeout
             )

    assert {:ok, []} = Journal.list_operator_holds(s.journal, 1, 128, 5_000)
  end

  @tag :tmp_dir
  @tag :publish
  test "disk error and unavailable remote fail safely", s do
    {:ok, worktree} = Workspace.create(s.workspace, "issue-4", s.base)
    desired = candidate(s, worktree, "desired")
    dispatch = inject([:workspace, :before_publish], {:error, :unexpected_dispatch})

    intent =
      inject([:journal, :append], {:error, :enospc},
        times: 1,
        when: &(&1.run_id == s.run.id)
      )

    assert {:error, {:storage, :enospc}} =
             Workspace.publish(
               s.workspace,
               {:local, @publish},
               s.base,
               desired,
               receipt(desired),
               s.journal,
               ID.new!()
             )

    assert Fault.hits(intent) == 1
    assert Fault.hits(dispatch) == 0
    Fault.clear(dispatch)

    inject([:workspace, :before_publish], :kill, times: 1)

    crash(s.tasks, fn ->
      Workspace.publish(
        s.workspace,
        {:remote, s.remote, @publish},
        s.base,
        desired,
        receipt(desired),
        s.journal,
        ID.new!()
      )
    end)

    File.rename!(s.remote, s.remote <> "-offline")

    assert {:ok, _} =
             Journal.reconcile(
               s.journal,
               &Workspace.check_effect(s.workspace, &1, [s.remote]),
               @reconcile_timeout
             )

    assert {:ok, [_]} = Journal.list_operator_holds(s.journal, 1, 128, 5_000)
    assert git(s.tasks, s.remote <> "-offline", ["rev-parse", @publish]) == s.base
  end

  defp candidate(s, worktree, contents) do
    File.write!(Path.join(worktree.path, "file"), contents <> "\n")
    git(s.tasks, worktree.path, ["add", "file"])

    assert {:ok, hash} =
             Workspace.make_candidate(s.workspace, worktree.issue, s.journal, ID.new!())

    hash
  end

  defp issue_path(root, issue) do
    {:ok, normalized} = AB.Platform.Path.normalize(root)
    {:ok, path} = AB.Workspace.Worktrees.issue_path(normalized, issue)
    path
  end

  defp receipt(hash) do
    {:ok, receipt} = Receipt.new(hash, ["mix check"], :passed)
    receipt
  end

  defp inject(point, action, opts \\ []) do
    ref = Fault.inject(point, action, Keyword.put_new(opts, :scope, :global))
    on_exit(fn -> Fault.clear(ref) end)
    ref
  end

  defp open_journal(log, run) do
    assert {:ok, {journal, _}} = Journal.open(Disk, [root: log], run, 5_000)
    on_exit(fn -> Journal.close(journal, 5_000) end)
    journal
  end

  defp crash(supervisor, fun) do
    %Task{pid: pid, ref: ref} = Task.Supervisor.async_nolink(supervisor, fun)

    try do
      receive do
        {:DOWN, ^ref, :process, ^pid, :killed} -> :ok
        {:DOWN, ^ref, :process, ^pid, reason} -> flunk("Crash task exited: #{inspect(reason)}")
        {^ref, result} -> flunk("Crash task returned before its fault: #{inspect(result)}")
      after
        @crash_timeout -> flunk("Crash task did not reach its fault within #{@crash_timeout} ms")
      end
    after
      if Process.alive?(pid), do: Process.exit(pid, :kill)
      Process.demonitor(ref, [:flush])
    end
  end

  defp git(tasks, dir, args) do
    settings = [
      "core.longpaths=true",
      "core.autocrlf=false",
      "commit.gpgsign=false",
      "user.name=Workspace Test",
      "user.email=workspace@example.invalid",
      "protocol.file.allow=always"
    ]

    prefix = Enum.flat_map(settings, &["-c", &1])

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        System.cmd("git", prefix ++ ["-C", dir] ++ args,
          stderr_to_stdout: true,
          env: [
            {"GIT_ALLOW_PROTOCOLS", "file"},
            {"GIT_TERMINAL_PROMPT", "0"},
            {"GIT_CONFIG_NOSYSTEM", "1"},
            {"GIT_CONFIG_GLOBAL",
             if(match?({:win32, _}, :os.type()), do: "NUL", else: "/dev/null")}
          ]
        )
      end)

    case Task.yield(task, @fixture_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, code}} ->
        assert code == 0, output
        String.trim(output)

      {:exit, reason} ->
        flunk("Fixture Git #{hd(args)} exited: #{inspect(reason)}")

      nil ->
        flunk("Fixture Git #{hd(args)} exceeded #{@fixture_timeout} ms")
    end
  end
end
