defmodule AB.Tools.ElishHeredocAndPwshTest do
  use ExUnit.Case, async: true

  alias AB.Tools.{Context, Elish, Policy}

  @moduletag :tmp_dir

  defp make_context(worktree) do
    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["bash", "shell"],
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree]
      )

    {:ok, actor} = Policy.new_actor("heredoc-actor", role)
    {:ok, ctx} = Context.new(run_id: AB.Data.ID.new!(), actor: actor, worktree: worktree)
    ctx
  end

  test "pure-Elixir POSIX heredoc creates/appends files cross-OS and preserves LF/CRLF", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    ctx = make_context(worktree)

    # 1. Create a new file in a nested directory via cat << 'EOF' > path (LF by default)
    cmd1 = """
    cat << 'EOF' > sub/hello.py
    def greet(name):
        return f"hello {name}"
    EOF
    """

    assert {:ok, res1} = Elish.run(cmd1, worktree, ctx)
    assert res1["exit_code"] == 0
    assert res1["tier"] == "builtin"

    assert File.read!(Path.join(worktree, "sub/hello.py")) ==
             "def greet(name):\n    return f\"hello {name}\"\n"

    # 2. Append via cat >> path << 'EOF'
    cmd2 = """
    cat >> sub/hello.py << 'EOF'
    print(greet("world"))
    EOF
    """

    assert {:ok, res2} = Elish.run(cmd2, worktree, ctx)
    assert res2["exit_code"] == 0
    assert res2["tier"] == "builtin"

    assert File.read!(Path.join(worktree, "sub/hello.py")) ==
             "def greet(name):\n    return f\"hello {name}\"\nprint(greet(\"world\"))\n"

    # 3. Preserve CRLF when overwriting an existing CRLF file
    crlf_file = Path.join(worktree, "win.cfg")
    File.write!(crlf_file, "a=1\r\nb=2\r\n")

    cmd3 = """
    cat << 'END' > win.cfg
    a=10
    b=20
    END
    """

    assert {:ok, res3} = Elish.run(cmd3, worktree, ctx)
    assert res3["exit_code"] == 0
    assert File.read!(crlf_file) == "a=10\r\nb=20\r\n"

    # 4. Reject path traversal outside worktree
    escape_cmd = """
    cat << 'EOF' > ../escaped.txt
    nope
    EOF
    """

    assert {:error, _reason} = Elish.run(escape_cmd, worktree, ctx)
    refute File.exists?(Path.join(root, "escaped.txt"))
  end

  test "builtin > redirect preserves existing CRLF and LF line endings", %{tmp_dir: root} do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    ctx = make_context(worktree)

    crlf_file = Path.join(worktree, "existing_crlf.txt")
    File.write!(crlf_file, "old1\r\nold2\r\n")

    assert {:ok, %{"exit_code" => 0}} =
             Elish.run("echo updated > existing_crlf.txt", worktree, ctx)

    assert File.read!(crlf_file) == "updated\r\n"
  end

  if match?({:win32, _}, :os.type()) do
    test "PwshSession handles explicit `exit N` cleanly and transparently restarts on next call",
         %{
           tmp_dir: root
         } do
      worktree = Path.join(root, "wt")
      File.mkdir_p!(worktree)
      ctx = make_context(worktree)
      session_key = {:test_exit_recovery, System.unique_integer([:positive])}

      on_exit(fn -> AB.Tools.PwshSession.stop(session_key) end)

      # Command that prints output and calls `exit 7` must return exit_code 7 + output,
      # NOT {:error, {:process_start_failed, :session_crashed}}!
      assert {:ok, res1} =
               Elish.run(
                 "Write-Output 'before-exit'; exit 7",
                 worktree,
                 ctx,
                 session_key: session_key
               )

      assert res1["exit_code"] == 7
      assert res1["output"] =~ "before-exit"

      # Next command on the same session_key lazily boots a fresh pwsh and succeeds!
      assert {:ok, res2} =
               Elish.run(
                 "Write-Output 'after-restart'",
                 worktree,
                 ctx,
                 session_key: session_key
               )

      assert res2["exit_code"] == 0
      assert res2["output"] =~ "after-restart"
    end
  end
end
