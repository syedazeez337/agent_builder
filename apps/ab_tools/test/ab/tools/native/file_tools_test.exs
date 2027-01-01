defmodule AB.Tools.Native.FileToolsTest do
  use ExUnit.Case, async: true

  alias AB.Observe.Clock
  alias AB.Platform
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools
  alias AB.Tools.{Context, Native, Policy, Registry, Result, Untrusted}
  alias AB.Tools.Native.{PathGuard, PathLock}
  alias AB.Tools.Testing.MemoryJournal

  setup do
    registry = start_supervised!({Registry, max_tools: 16})
    :ok = Native.register_all(registry)

    task_sup = start_supervised!({Task.Supervisor, max_children: 8})
    journal_server = start_supervised!(MemoryJournal)
    {:ok, {journal, run} = bound_journal} = MemoryJournal.open_run(journal_server)

    unique = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "ab_tools_native_files_#{unique}")
    worktree_raw = Path.join(base, "worktree")
    outside_raw = Path.join(base, "outside")
    File.mkdir_p!(worktree_raw)
    File.mkdir_p!(outside_raw)

    on_exit(fn -> File.rm_rf(base) end)

    {:ok, worktree} = ABPath.normalize(worktree_raw)
    {:ok, outside} = ABPath.normalize(outside_raw)

    {:ok, worker_role} = Policy.role(:worker, path_scopes: [worktree])
    {:ok, worker} = Policy.new_actor("worker-1", worker_role)

    {:ok, context} =
      Context.new(
        run_id: run.id,
        actor: worker,
        worktree: worktree,
        credentials: %{
          model_api: "secret-model-api-token-98765",
          forge_read: "secret-forge-read-token-54321"
        }
      )

    {:ok,
     registry: registry,
     task_sup: task_sup,
     journal_server: journal_server,
     journal: journal,
     bound_journal: bound_journal,
     run: run,
     worktree: worktree,
     outside: outside,
     context: context}
  end

  test "read_file returns untrusted envelope with snapshot and supports line ranges", ctx do
    file_path = Path.join(ctx.worktree, "notes.txt")
    File.write!(file_path, "line 1\nline 2\nline 3\nline 4\n")

    assert {:ok, %Result{tool: "read_file", untrusted: true, output: %Untrusted{} = env}} =
             dispatch(ctx, "read_file", %{"path" => "notes.txt"})

    assert env.source == "read_file"
    assert env.content["content"] == "line 1\nline 2\nline 3\nline 4\n"
    assert env.content["total_lines"] == 4
    assert env.content["line_ending"] == "lf"
    assert String.starts_with?(env.content["snapshot"], "sha256:")

    assert {:ok, %Result{output: %Untrusted{content: ranged}}} =
             dispatch(ctx, "read_file", %{
               "path" => "notes.txt",
               "start_line" => 2,
               "end_line" => 3
             })

    assert ranged["content"] == "line 2\nline 3\n"
    assert ranged["start_line"] == 2
    assert ranged["end_line"] == 3
    assert ranged["snapshot"] == env.content["snapshot"]
  end

  test "stale edit is rejected and leaves file unchanged", ctx do
    file_path = Path.join(ctx.worktree, "app.ex")
    File.write!(file_path, "defmodule App do\n  def v, do: 1\nend\n")

    assert {:ok, %Result{output: %Untrusted{content: read_out}}} =
             dispatch(ctx, "read_file", %{"path" => "app.ex"})

    old_snapshot = read_out["snapshot"]

    # Modify the file externally after the read.
    external_content = "defmodule App do\n  def v, do: 99\nend\n"
    File.write!(file_path, external_content)

    assert {:error, {:tool_failed, :stale_snapshot, _intent_id}} =
             dispatch(ctx, "edit_file", %{
               "path" => "app.ex",
               "snapshot" => old_snapshot,
               "old_string" => "def v, do: 1",
               "new_string" => "def v, do: 2"
             })

    # File on disk must remain completely unchanged.
    assert File.read!(file_path) == external_content
  end

  test "concurrent edits with the same snapshot serialize so only one succeeds", ctx do
    file_path = Path.join(ctx.worktree, "race.ex")
    File.write!(file_path, "value = 1\n")

    assert {:ok, %Result{output: %Untrusted{content: read_out}}} =
             dispatch(ctx, "read_file", %{"path" => "race.ex"})

    snap = read_out["snapshot"]

    t1 =
      Task.async(fn ->
        dispatch(ctx, "edit_file", %{
          "path" => "race.ex",
          "snapshot" => snap,
          "old_string" => "value = 1",
          "new_string" => "value = 2"
        })
      end)

    t2 =
      Task.async(fn ->
        dispatch(ctx, "edit_file", %{
          "path" => "race.ex",
          "snapshot" => snap,
          "old_string" => "value = 1",
          "new_string" => "value = 3"
        })
      end)

    results = [Task.await(t1, 10_000), Task.await(t2, 10_000)]

    assert Enum.count(results, &match?({:ok, %Result{}}, &1)) == 1
    assert Enum.count(results, &match?({:error, {:tool_failed, :stale_snapshot, _}}, &1)) == 1
    assert File.read!(file_path) in ["value = 2\n", "value = 3\n"]
  end

  test "edit_file supports exact string and line range edits and preserves CRLF", ctx do
    file_path = Path.join(ctx.worktree, "win.txt")
    File.write!(file_path, "first\r\nsecond\r\nthird\r\n")

    assert {:ok, %Result{output: %Untrusted{content: read1}}} =
             dispatch(ctx, "read_file", %{"path" => "win.txt"})

    assert read1["line_ending"] == "crlf"

    assert {:ok, %Result{untrusted: false, output: edit1}} =
             dispatch(ctx, "edit_file", %{
               "path" => "win.txt",
               "snapshot" => read1["snapshot"],
               "old_string" => "first\nsecond",
               "new_string" => "FIRST\nSECOND"
             })

    assert edit1["line_ending"] == "crlf"
    assert edit1["replacements"] == 1
    assert File.read!(file_path) == "FIRST\r\nSECOND\r\nthird\r\n"

    # Follow-up line range edit using the new snapshot returned by edit_file.
    assert {:ok, %Result{output: edit2}} =
             dispatch(ctx, "edit_file", %{
               "path" => "win.txt",
               "snapshot" => edit1["snapshot"],
               "start_line" => 2,
               "end_line" => 3,
               "new_string" => "TWO\nTHREE"
             })

    assert edit2["line_ending"] == "crlf"
    assert File.read!(file_path) == "FIRST\r\nTWO\r\nTHREE\r\n"
  end

  test "create_file publishes atomically via AB.Platform.Files and refuses existing paths", ctx do
    assert {:ok, %Result{untrusted: false, output: created}} =
             dispatch(ctx, "create_file", %{
               "path" => "nested/hello.txt",
               "content" => "hello world\n",
               "create_parents" => true
             })

    assert created["path"] == "nested/hello.txt"
    assert File.read!(Path.join(ctx.worktree, "nested/hello.txt")) == "hello world\n"

    # Second create_file on the same path must refuse with :eexist and leave content intact.
    assert {:error, {:tool_failed, :eexist, _intent_id}} =
             dispatch(ctx, "create_file", %{
               "path" => "nested/hello.txt",
               "content" => "overwritten"
             })

    assert File.read!(Path.join(ctx.worktree, "nested/hello.txt")) == "hello world\n"

    # Missing parent with create_parents: false fails cleanly without leaving a partial file.
    assert {:error, {:tool_failed, :enoent, _intent_id}} =
             dispatch(ctx, "create_file", %{
               "path" => "no_such_dir/file.txt",
               "content" => "never",
               "create_parents" => false
             })

    refute File.exists?(Path.join(ctx.worktree, "no_such_dir/file.txt"))

    # Default create_parents: true automatically creates missing parents inside the worktree.
    assert {:ok, %Result{untrusted: false, output: auto_created}} =
             dispatch(ctx, "create_file", %{
               "path" => "auto_parent/sub/file.txt",
               "content" => "created\n"
             })

    assert auto_created["path"] == "auto_parent/sub/file.txt"
    assert File.read!(Path.join(ctx.worktree, "auto_parent/sub/file.txt")) == "created\n"
  end

  test "forbidden role and path traversal are refused before running or journaling", ctx do
    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             dispatch(ctx, "read_file", %{"path" => "../outside/secret.txt"})

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             dispatch(ctx, "create_file", %{"path" => "../outside/new.txt", "content" => "nope"})

    {:ok, reviewer_role} = Policy.role(:reviewer, path_scopes: [ctx.worktree])
    {:ok, reviewer} = Policy.new_actor("reviewer-1", reviewer_role)

    {:ok, reviewer_ctx} =
      Context.new(run_id: ctx.run.id, actor: reviewer, worktree: ctx.worktree)

    assert {:error, {:forbidden, {:effect_class, :write}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "create_file",
               %{"path" => "blocked.txt", "content" => "no"},
               reviewer_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert MemoryJournal.records(ctx.journal_server) == []
  end

  test "symlink or junction escape outside worktree is refused for read, edit, and create", ctx do
    outside_file = Path.join(ctx.outside, "secret.txt")
    File.write!(outside_file, "outside secret\n")

    dir_link = Path.join(ctx.worktree, "escape_dir")
    :ok = create_dir_link!(ctx.outside, dir_link)

    assert {:error, {:tool_failed, %Untrusted{content: :symlink_escape}, _id}} =
             dispatch(ctx, "read_file", %{"path" => "escape_dir/secret.txt"})

    assert {:error, {:tool_failed, :symlink_escape, _id}} =
             dispatch(ctx, "edit_file", %{
               "path" => "escape_dir/secret.txt",
               "snapshot" => "sha256:" <> String.duplicate("0", 64),
               "old_string" => "outside",
               "new_string" => "pwned"
             })

    assert {:error, {:tool_failed, :symlink_escape, _id}} =
             dispatch(ctx, "create_file", %{
               "path" => "escape_dir/created.txt",
               "content" => "escaped"
             })

    refute File.exists?(Path.join(ctx.outside, "created.txt"))
    assert File.read!(outside_file) == "outside secret\n"

    # Also test a direct file symlink when the host permits creating file symlinks.
    file_link = Path.join(ctx.worktree, "escape_file.txt")

    if File.ln_s(outside_file, file_link) == :ok do
      assert {:error, {:tool_failed, %Untrusted{content: :symlink_escape}, _id}} =
               dispatch(ctx, "read_file", %{"path" => "escape_file.txt"})
    end
  end

  test "timed-out path lock acquire withdraws request without stranding lock", ctx do
    lock = start_supervised!({PathLock, name: nil})
    clock = Clock.system()
    path = Path.join(ctx.worktree, "contended.ex")
    test_pid = self()

    holder =
      Task.async(fn ->
        PathLock.with_lock(
          path,
          Clock.monotonic_time(clock) + 5_000,
          clock,
          fn ->
            send(test_pid, :locked)

            receive do
              :release -> :ok
            after
              5_000 -> :timeout
            end
          end,
          lock
        )
      end)

    assert_receive :locked, 1_000

    # Long-lived waiter times out while staying alive.
    waiter =
      Task.async(fn ->
        res =
          PathLock.with_lock(
            path,
            Clock.monotonic_time(clock) + 40,
            clock,
            fn -> :should_not_run end,
            lock
          )

        send(test_pid, {:waiter_result, res})

        receive do
          :done -> :ok
        after
          5_000 -> :ok
        end
      end)

    assert_receive {:waiter_result, {:error, :timeout}}, 2_000
    assert Process.alive?(waiter.pid)

    send(holder.pid, :release)
    assert :ok = Task.await(holder, 5_000)

    # A new caller must acquire immediately even though the timed-out waiter is still alive.
    assert :acquired =
             PathLock.with_lock(
               path,
               Clock.monotonic_time(clock) + 1_000,
               clock,
               fn -> :acquired end,
               lock
             )

    send(waiter.pid, :done)
    assert :ok = Task.await(waiter, 5_000)
  end

  test "ranged read redacts multiline PEM private key while preserving line numbers", ctx do
    pem_file = Path.join(ctx.worktree, "key.pem")

    File.write!(
      pem_file,
      "header\n-----BEGIN RSA PRIVATE KEY-----\n" <>
        "MIIEowIBAAKCAQEAtokenbodyline1\nMIIEowIBAAKCAQEAtokenbodyline2\n" <>
        "-----END RSA PRIVATE KEY-----\nfooter\n"
    )

    # Request only lines 3..4 (key body, without BEGIN/END lines).
    assert {:ok, %Result{output: %Untrusted{content: out}}} =
             dispatch(ctx, "read_file", %{
               "path" => "key.pem",
               "start_line" => 3,
               "end_line" => 4
             })

    assert out["total_lines"] == 6
    assert out["content"] == "[REDACTED]\n[REDACTED]\n"
    refute String.contains?(out["content"], "MIIEowIBAAKCAQEAtokenbodyline1")
    refute String.contains?(out["content"], "MIIEowIBAAKCAQEAtokenbodyline2")

    # Line 6 must still address footer on disk.
    assert {:ok, %Result{output: %Untrusted{content: footer_out}}} =
             dispatch(ctx, "read_file", %{
               "path" => "key.pem",
               "start_line" => 6,
               "end_line" => 6
             })

    assert footer_out["total_lines"] == 6
    assert footer_out["content"] == "footer\n"

    journal_dump = inspect(MemoryJournal.records(ctx.journal_server))
    refute String.contains?(journal_dump, "MIIEowIBAAKCAQEAtokenbodyline1")
    refute String.contains?(journal_dump, "MIIEowIBAAKCAQEAtokenbodyline2")
  end

  test "bounded read stops at max_bytes + 1 and retries Windows sharing violations (W6/W9)",
       ctx do
    # Verify read_bounded never reads past max_bytes + 1 even if a file grows.
    counter = :counters.new(1, [])

    result =
      PathGuard.read_bounded("virtual", 10,
        open: fn _p -> {:ok, :fake_io} end,
        read: fn :fake_io, n ->
          :counters.add(counter, 1, 1)
          {:ok, String.duplicate("x", n)}
        end,
        close: fn :fake_io -> :ok end
      )

    assert result == {:error, :file_too_large}
    assert :counters.get(counter, 1) == 1

    # Verify read_file enforces max_file_bytes.
    big_file = Path.join(ctx.worktree, "big.txt")
    File.write!(big_file, String.duplicate("a", 200))
    tight_ctx = %{ctx.context | metadata: %{max_file_bytes: 50}}

    assert {:error, {:tool_failed, %Untrusted{content: :file_too_large}, _id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "read_file",
               %{"path" => "big.txt"},
               tight_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    # Verify W6 preflight stat/lstat retry on transient Windows :eacces/:ebusy.
    stat_attempts = :counters.new(1, [])

    flaky_stat = fn _p ->
      n = :counters.get(stat_attempts, 1)
      :counters.add(stat_attempts, 1, 1)
      if n < 2, do: {:error, :eacces}, else: {:ok, %File.Stat{type: :regular, size: 1}}
    end

    assert {:ok, %File.Stat{type: :regular}} =
             PathGuard.safe_stat("virtual",
               os: :windows,
               sleep: fn _ms -> :ok end,
               stat: flaky_stat
             )

    assert :counters.get(stat_attempts, 1) == 3
  end

  test "rejects binary files cleanly (W9)", ctx do
    bin_path = Path.join(ctx.worktree, "blob.bin")
    File.write!(bin_path, <<0, 1, 2, 255, 254>>)

    assert {:error, {:tool_failed, %Untrusted{content: :binary_file}, _id}} =
             dispatch(ctx, "read_file", %{"path" => "blob.bin"})
  end

  defp dispatch(ctx, tool, input) do
    Tools.dispatch(
      ctx.bound_journal,
      tool,
      input,
      ctx.context,
      registry: ctx.registry,
      task_supervisor: ctx.task_sup
    )
  end

  defp create_dir_link!(target, link_path) do
    case File.ln_s(target, link_path) do
      :ok ->
        :ok

      {:error, :eperm} ->
        if Platform.os_family() == :windows do
          win_link = String.replace(link_path, "/", "\\")
          win_target = String.replace(target, "/", "\\")
          {_, 0} = System.cmd("cmd.exe", ["/d", "/c", "mklink", "/J", win_link, win_target])
          :ok
        else
          flunk("could not create symlink: :eperm")
        end
    end
  end
end
