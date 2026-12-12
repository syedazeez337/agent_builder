defmodule AB.Tools.Native.SearchTest do
  # async: false because one test temporarily sets GIT_INDEX_FILE in the host
  # environment to prove git selector variables cannot redirect search.
  use ExUnit.Case, async: false

  alias AB.Platform
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools
  alias AB.Tools.{Context, Native, Policy, Registry, Result, Untrusted}
  alias AB.Tools.Testing.MemoryJournal

  setup do
    prev_backend = Application.get_env(:ab_tools, :search_backend, :beam)
    Application.put_env(:ab_tools, :search_backend, :git)
    on_exit(fn -> Application.put_env(:ab_tools, :search_backend, prev_backend) end)

    registry = start_supervised!({Registry, max_tools: 16})
    :ok = Native.register_all(registry)

    task_sup = start_supervised!({Task.Supervisor, max_children: 8})
    journal_server = start_supervised!(MemoryJournal)
    {:ok, {journal, run} = bound_journal} = MemoryJournal.open_run(journal_server)

    unique = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "ab_tools_native_search_#{unique}")
    repo_raw = Path.join(base, "repo")
    plain_raw = Path.join(base, "plain")
    outside_raw = Path.join(base, "outside")
    File.mkdir_p!(Path.join(repo_raw, "lib"))
    File.mkdir_p!(Path.join(plain_raw, "src"))
    File.mkdir_p!(outside_raw)

    on_exit(fn -> File.rm_rf(base) end)

    {:ok, repo} = ABPath.normalize(repo_raw)
    {:ok, plain} = ABPath.normalize(plain_raw)
    {:ok, outside} = ABPath.normalize(outside_raw)

    init_git_repo!(repo)

    File.write!(Path.join(plain, "src/alpha.txt"), "hello world\nalpha_tok\nneedle_here\n")
    File.write!(Path.join(plain, "src/binary.bin"), <<0, 1, 2, 0, "needle_here">>)
    File.write!(Path.join(outside, "secret.txt"), "outside needle_here\n")

    {:ok,
     registry: registry,
     task_sup: task_sup,
     journal_server: journal_server,
     journal: journal,
     bound_journal: bound_journal,
     run: run,
     repo: repo,
     plain: plain,
     outside: outside}
  end

  test "search uses git ls-files -z and git grep -n -z -E with Unicode and colon paths", ctx do
    context = build_context(ctx, ctx.repo)

    assert {:ok, %Result{tool: "search", untrusted: true, output: %Untrusted{content: list_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "."},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert list_out["backend"] == "git"
    assert list_out["mode"] == "files"
    assert "lib/sample.ex" in list_out["files"]
    assert "README.md" in list_out["files"]
    assert "café.txt" in list_out["files"]

    # ERE alternation (alpha_tok|find_me) works consistently via git grep -E.
    assert {:ok, %Result{output: %Untrusted{content: grep_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "alpha_tok|find_me"},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert grep_out["backend"] == "git"
    assert grep_out["mode"] == "grep"

    assert Enum.any?(grep_out["matches"], fn m ->
             m["path"] == "lib/sample.ex" and m["line"] == 2 and
               String.contains?(m["text"], "find_me")
           end)

    assert Enum.any?(grep_out["matches"], fn m ->
             m["path"] == "café.txt" and m["line"] == 1
           end)

    if Platform.os_family() != :windows do
      assert Enum.any?(grep_out["matches"], fn m ->
               m["path"] == "a:b.txt" and m["line"] == 1 and
                 String.contains?(m["text"], "find_me")
             end)
    end

    # No matches returns an empty list rather than an error.
    assert {:ok, %Result{output: %Untrusted{content: empty_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "definitely_not_present_xyz"},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert empty_out["matches"] == []
  end

  test "search ignores poisoned GIT_INDEX_FILE, GIT_COMMON_DIR, and grep.column config", ctx do
    git!(ctx.repo, ["config", "grep.column", "true"])

    orig_index = System.get_env("GIT_INDEX_FILE")
    orig_common = System.get_env("GIT_COMMON_DIR")

    on_exit(fn ->
      restore_env("GIT_INDEX_FILE", orig_index)
      restore_env("GIT_COMMON_DIR", orig_common)
    end)

    System.put_env("GIT_INDEX_FILE", Path.join(ctx.outside, "nonexistent_index"))
    System.put_env("GIT_COMMON_DIR", ctx.outside)

    context = build_context(ctx, ctx.repo)

    assert {:ok, %Result{output: %Untrusted{content: list_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "."},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert list_out["backend"] == "git"
    assert "lib/sample.ex" in list_out["files"]

    assert {:ok, %Result{output: %Untrusted{content: grep_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "find_me", "fixed_strings" => true},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert grep_out["backend"] == "git"

    assert Enum.any?(grep_out["matches"], fn m ->
             m["path"] == "lib/sample.ex" and m["line"] == 2 and
               String.trim(m["text"]) == "# find_me"
           end)
  end

  test "search falls back to bounded Elixir walker outside git repositories", ctx do
    context = build_context(ctx, ctx.plain)

    assert {:ok, %Result{untrusted: true, output: %Untrusted{content: list_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "."},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert list_out["backend"] == "walker"
    assert list_out["mode"] == "files"
    assert "src/alpha.txt" in list_out["files"]

    # ERE alternation works identically in the walker.
    assert {:ok, %Result{output: %Untrusted{content: grep_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "alpha_tok|NO_MATCH"},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert grep_out["backend"] == "walker"
    assert grep_out["mode"] == "grep"

    assert [%{"path" => "src/alpha.txt", "line" => 2, "text" => "alpha_tok"}] =
             grep_out["matches"]

    # Walker stops at max_walk_entries and reports truncated: true.
    for i <- 1..10 do
      File.write!(Path.join(ctx.plain, "src/extra_#{i}.txt"), "item #{i}\n")
    end

    capped_ctx = %{context | metadata: %{max_walk_entries: 4}}

    assert {:ok, %Result{output: %Untrusted{content: capped_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "."},
               capped_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert capped_out["truncated"] == true
    assert length(capped_out["files"]) <= 4
  end

  test "search refuses path traversal and symlink escapes", ctx do
    context = build_context(ctx, ctx.plain)

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "../outside"},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    link_dir = Path.join(ctx.plain, "linked_out")
    :ok = create_dir_link!(ctx.outside, link_dir)

    assert {:error, {:tool_failed, %Untrusted{content: :symlink_escape}, _id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "linked_out"},
               context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )
  end

  test "multiline PEM private key never leaks and preserves line numbers", ctx do
    pem_body =
      "header\n" <>
        "-----BEGIN RSA PRIVATE KEY-----\n" <>
        "MIIEowIBAAKCAQEAtokenbodyline1\n" <>
        "MIIEowIBAAKCAQEAtokenbodyline2\n" <>
        "-----END RSA PRIVATE KEY-----\n" <>
        "pem_footer_marker\n"

    File.write!(Path.join(ctx.plain, "src/pem.txt"), pem_body)
    File.write!(Path.join(ctx.repo, "pem.txt"), pem_body)
    git!(ctx.repo, ["add", "pem.txt"])
    git!(ctx.repo, ["commit", "-m", "Add pem fixture"])

    # Walker search redacts line-by-line before matching and preserves line 6 for footer.
    walker_ctx = build_context(ctx, ctx.plain)

    assert {:ok, %Result{output: %Untrusted{content: walker_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "MIIEowIBAAKCAQEA"},
               walker_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert walker_out["matches"] == []

    assert {:ok, %Result{output: %Untrusted{content: footer_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "pem_footer_marker"},
               walker_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert [%{"path" => "src/pem.txt", "line" => 6, "text" => "pem_footer_marker"}] =
             footer_out["matches"]

    # Git grep redacts matched files as a whole so PEM body lines become [REDACTED].
    git_ctx = build_context(ctx, ctx.repo)

    assert {:ok, %Result{output: %Untrusted{content: git_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "MIIEowIBAAKCAQEA"},
               git_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert git_out["backend"] == "git"
    assert git_out["matches"] != []

    for match <- git_out["matches"] do
      refute String.contains?(match["text"], "MIIEowIBAAKCAQEAtokenbodyline1")
      refute String.contains?(match["text"], "MIIEowIBAAKCAQEAtokenbodyline2")
      assert match["text"] == "[REDACTED]"
    end

    journal_dump = inspect(MemoryJournal.records(ctx.journal_server))
    refute String.contains?(journal_dump, "MIIEowIBAAKCAQEAtokenbodyline1")
    refute String.contains?(journal_dump, "MIIEowIBAAKCAQEAtokenbodyline2")
  end

  test "git grep redacts PEM body line even when the same text appears outside the key block",
       ctx do
    duplicate_line = "MIIEowIBAAKCAQEAduplicatedkeybodyline"

    content =
      "header\n" <>
        "-----BEGIN RSA PRIVATE KEY-----\n" <>
        duplicate_line <>
        "\n" <>
        "-----END RSA PRIVATE KEY-----\n" <>
        "ordinary note: " <> duplicate_line <> "\n"

    File.write!(Path.join(ctx.repo, "dup_pem.txt"), content)
    git!(ctx.repo, ["add", "dup_pem.txt"])
    git!(ctx.repo, ["commit", "-m", "Add duplicate line pem fixture"])

    git_ctx = build_context(ctx, ctx.repo)

    assert {:ok, %Result{output: %Untrusted{content: git_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => duplicate_line},
               git_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               timeout_ms: 30_000
             )

    assert git_out["backend"] == "git"

    matches_by_line = Map.new(git_out["matches"], fn m -> {m["line"], m["text"]} end)
    assert matches_by_line[3] == "[REDACTED]"
    assert matches_by_line[5] == "ordinary note: " <> duplicate_line

    # Verify the PEM line's match record in the journal is redacted too.
    assert Enum.any?(MemoryJournal.records(ctx.journal_server), fn rec ->
             text = inspect(rec)
             String.contains?(text, "\"line\" => 3") and String.contains?(text, "[REDACTED]")
           end)
  end

  test "search accepts a single regular file path when query is given, and rejects without query",
       ctx do
    file_ctx = build_context(ctx, ctx.plain)

    assert {:ok, %Result{output: %Untrusted{content: out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "src/alpha.txt", "query" => "needle_here"},
               file_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert out["mode"] == "grep"
    assert [match] = out["matches"]
    assert match["line"] == 3
    assert match["text"] == "needle_here"

    assert {:error, {:tool_failed, %Untrusted{content: :enotdir}, _}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "src/alpha.txt"},
               file_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )
  end

  test "search ignores hostile .git/config core.fsmonitor and UNC gitdir/commondir targets",
       ctx do
    base = Path.dirname(ctx.plain)
    canary = Path.join(base, "fsmonitor_canary.txt")

    # Use the real initialized+committed repo (ctx.repo) so git loads the index
    # and would execute core.fsmonitor if -c core.fsmonitor=false were missing.
    config_path = Path.join(ctx.repo, ".git/config")
    orig_config = File.read!(config_path)
    on_exit(fn -> File.write!(config_path, orig_config) end)

    File.write!(
      config_path,
      orig_config <>
        "\n[core]\n\tfsmonitor = erl -noshell -eval \"file:write_file(\\\"#{String.replace(canary, "\\", "/")}\\\", <<\\\"pwned\\\">>), init:stop().\"\n"
    )

    repo_ctx = build_context(ctx, ctx.repo)

    assert {:ok, %Result{output: %Untrusted{content: out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => "."},
               repo_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert out["backend"] == "git"
    assert out["files"] != []
    refute File.exists?(canary)

    # Hostile UNC gitdir: and UNC commondir must fall back to walker.
    unc_repo = Path.join(base, "unc_gitfile_repo")
    File.mkdir_p!(unc_repo)
    File.write!(Path.join(unc_repo, ".git"), "gitdir: //127.0.0.1/share/evil\n")
    File.write!(Path.join(unc_repo, "note.txt"), "unc_safe_needle\n")
    unc_ctx = build_context(ctx, unc_repo)

    assert {:ok, %Result{output: %Untrusted{content: unc_out}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "search",
               %{"path" => ".", "query" => "unc_safe_needle"},
               unc_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert unc_out["backend"] == "walker"
    assert Enum.any?(unc_out["matches"], &(&1["text"] == "unc_safe_needle"))

    # PathGuard NT-form UNC & GLOBALROOT symlink target checks (cross-OS unit test).
    assert AB.Tools.Native.PathGuard.unsafe_link_target?("\\\\host\\share\\x", :windows)
    assert AB.Tools.Native.PathGuard.unsafe_link_target?("//host/share/x", :windows)
    assert AB.Tools.Native.PathGuard.unsafe_link_target?("\\\\?\\UNC\\host\\share\\x", :windows)
    assert AB.Tools.Native.PathGuard.unsafe_link_target?("\\??\\UNC\\host\\share\\x", :windows)

    assert AB.Tools.Native.PathGuard.unsafe_link_target?(
             "\\\\?\\GLOBALROOT\\Device\\Mup\\h\\s",
             :windows
           )

    refute AB.Tools.Native.PathGuard.unsafe_link_target?("C:\\worktree\\file.txt", :windows)

    assert AB.Tools.Native.PathGuard.clean_link_target("\\??\\UNC\\host\\share\\x", :windows) ==
             "//host\\share\\x"
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  defp build_context(ctx, worktree) do
    {:ok, role} = Policy.role(:worker, path_scopes: [worktree])
    {:ok, actor} = Policy.new_actor("worker-1", role)
    {:ok, context} = Context.new(run_id: ctx.run.id, actor: actor, worktree: worktree)
    context
  end

  defp init_git_repo!(repo) do
    File.write!(Path.join(repo, "README.md"), "# Test Repo\n")
    File.write!(Path.join(repo, "lib/sample.ex"), "defmodule Sample do\n  # find_me\nend\n")
    File.write!(Path.join(repo, "café.txt"), "alpha_tok unicode\n")

    if Platform.os_family() != :windows do
      File.write!(Path.join(repo, "a:b.txt"), "find_me colon path\n")
    end

    git!(repo, ["init"])
    git!(repo, ["config", "user.email", "test@example.com"])
    git!(repo, ["config", "user.name", "Test User"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "Initial commit"])
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
    output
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
