defmodule AB.Workspace.GitTest do
  use ExUnit.Case, async: false

  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Observe.Fault
  alias AB.Platform.Executable
  alias AB.Workspace
  alias AB.Workspace.Git
  alias AB.Workspace.Worktrees

  test "wall-clock changes do not consume the launch deadline" do
    clock = TestClock.clock(start_supervised!(TestClock))
    git = git(clock)

    ref =
      Fault.inject(
        [:workspace, :before_git],
        {:apply,
         fn _ ->
           :ok = TestClock.jump(clock, -86_400_000)
           :ok = TestClock.advance(clock, 2_000)
         end}
      )

    on_exit(fn -> Fault.clear(ref) end)

    assert {:error, :timeout} = Git.run(git, :version, ["--version"])
  end

  test "refuses inherited repository selectors before launching Git" do
    previous = System.get_env("GIT_DIR")
    System.put_env("GIT_DIR", "unrelated-repo")

    on_exit(fn ->
      if previous, do: System.put_env("GIT_DIR", previous), else: System.delete_env("GIT_DIR")
    end)

    assert {:error, :unsafe_git_environment} =
             Git.run(git(AB.Observe.Clock.system()), :version, ["--version"])
  end

  test "an operation deadline takes precedence over the command timeout" do
    clock = TestClock.clock(start_supervised!(TestClock))
    git = %{git(clock) | deadline: AB.Observe.Clock.monotonic_time(clock) + 100}

    ref =
      Fault.inject(
        [:workspace, :before_git],
        {:apply, fn _ -> TestClock.advance(clock, 100) end}
      )

    on_exit(fn -> Fault.clear(ref) end)
    assert {:error, :timeout} = Git.run(git, :version, ["--version"])
  end

  test "Git exit errors preserve bounded diagnostics without paths or credentials" do
    output =
      "unrelated stdout\n" <>
        "fatal: '$GIT_DIR' too big\r\n" <>
        "fatal: gitfile does not point to a valid repository: C:/private/location/.git\n" <>
        "fatal: Unable to create 'C:/private/location/index.lock': File exists.\n" <>
        "fatal: unable to access 'https://user:secret-token@example.invalid/private': " <>
        "The requested URL returned error: 403\n" <>
        "remote: Authorization: Bearer secret-token\n" <>
        String.duplicate("error: unknown text containing secret-token\n", 300)

    assert {:error, {:git_exit, :worktree_remove, 128, excerpt}} =
             Git.exit_error(:worktree_remove, 128, output)

    assert excerpt =~ ~S(fatal: '$GIT_DIR' too big)
    assert excerpt =~ "gitfile does not point to a valid repository"
    assert excerpt =~ "index.lock"
    assert excerpt =~ "File exists"
    assert excerpt =~ "The requested URL returned error: 403"
    refute excerpt =~ "secret-token"
    refute excerpt =~ "private"
    refute excerpt =~ "unrelated stdout"
    assert byte_size(excerpt) <= 1024
  end

  @tag :tmp_dir
  test "marker cleanup bounds Windows sharing retries without a native Git command", %{
    tmp_dir: dir
  } do
    marker = Path.join(dir, "issue.ready")
    File.write!(marker, "1")
    git = git({__MODULE__, self()})
    ref = Fault.error_at([:workspace, :before_remove_marker], :ebusy)
    on_exit(fn -> Fault.clear(ref) end)

    assert {:error, :ebusy} = Worktrees.remove_marker(git, marker)
    assert File.read!(marker) == "1"

    delays = if AB.Platform.os_family() == :windows, do: [10, 20, 40], else: []
    for delay <- delays, do: assert_received({:backoff, ^delay})
    refute_received {:backoff, _}
    assert Fault.hits(ref) == length(delays) + 1

    Fault.clear(ref)
    assert :ok = Worktrees.remove_marker(git, marker)
    refute File.exists?(marker)
  end

  @tag :tmp_dir
  test "new worktrees use short paths and existing issue pins keep their paths", %{tmp_dir: dir} do
    issue = "existing issue"
    {:ok, path} = Worktrees.issue_path(dir, issue)
    assert byte_size(Path.basename(path)) <= 28

    legacy = "issue-" <> Base.encode16(:crypto.hash(:sha256, issue), case: :lower)
    state = Path.join(dir, ".state")
    File.mkdir!(state)
    File.write!(Path.join(state, legacy <> ".base"), String.duplicate("a", 40))

    assert Worktrees.issue_path(dir, issue) == {:ok, Path.join(dir, legacy)}
  end

  test "Windows Git accepts a 227-byte administrative path and rejects 228 bytes" do
    common = "/" <> String.duplicate("a", 212) <> "é"
    assert :ok = Worktrees.validate_new_path(common, "/workspace/w", :windows)

    assert {:error, :worktree_path_too_long} =
             Worktrees.validate_new_path(common <> "a", "/workspace/w", :windows)
  end

  test "Windows Git accepts a 259-unit checkout path and rejects 260 UTF-16 units" do
    path = "/" <> String.duplicate("a", 254) <> "😀/w"
    assert :ok = Worktrees.validate_new_path("/repo/.git", path, :windows)

    assert {:error, :worktree_path_too_long} =
             Worktrees.validate_new_path("/repo/.git", path <> "a", :windows)
  end

  test "macOS repository keys canonicalize case and Unicode spelling" do
    composed = Path.expand("CAFÉ/.git")
    decomposed = Path.expand("cafe\u0301") <> "/./.git"
    key = Git.repository_key(composed, :macos)

    assert String.ends_with?(key, "/café/.git")
    assert Git.repository_key(decomposed, :macos) == key
  end

  @tag :tmp_dir
  @tag skip: AB.Platform.os_family() != :windows
  test "open rejects a Windows batch Git executable", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "git.cmd"), "@exit /b 0\r\n")
    previous = for var <- ["PATH", "PATHEXT"], do: {var, System.get_env(var)}

    try do
      System.put_env("PATH", dir)
      System.put_env("PATHEXT", ".CMD")

      assert {:error, :unsupported_git_executable} =
               Workspace.open(dir, Path.join(dir, "workspace"))
    after
      for {var, value} <- previous do
        if value, do: System.put_env(var, value), else: System.delete_env(var)
      end
    end
  end

  def monotonic_time(_state, :millisecond), do: 0

  def sleep(test, delay) do
    send(test, {:backoff, delay})
    :ok
  end

  defp git(clock) do
    %Git{
      repo: File.cwd!(),
      executable: %Executable{path: Path.expand("git.exe"), kind: :native},
      clock: clock,
      timeout: 2_000
    }
  end
end
