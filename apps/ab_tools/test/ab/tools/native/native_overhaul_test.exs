defmodule AB.Tools.Native.NativeOverhaulTest do
  use ExUnit.Case, async: true

  alias AB.Observe.Clock
  alias AB.Tools.{Context, Policy}
  alias AB.Tools.Native.{EditFile, Lines, ReadFile, Shell}

  defp make_context(worktree, credentials \\ %{}) do
    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["read_file", "edit_file", "shell"],
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree]
      )

    run_id = AB.Data.ID.new!("run")
    {:ok, actor} = Policy.new_actor(run_id, role)

    {:ok, context} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: worktree,
        credentials: credentials,
        clock: Clock.system()
      )

    deadline = Clock.monotonic_time(context.clock, :millisecond) + 30_000
    {context, deadline}
  end

  defp tmp_worktree do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ab_native_overhaul_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  test "edit_file applies atomic multi-hunk edits and preserves CRLF line endings" do
    wt = tmp_worktree()
    path = Path.join(wt, "crlf.txt")
    original = "alpha = 1\r\nbeta = 2\r\ngamma = 3\r\n"
    File.write!(path, original)

    {ctx, deadline} = make_context(wt)
    assert {:ok, %{"snapshot" => snap}} = ReadFile.call(%{"path" => path}, ctx, deadline)

    assert {:ok, %{"replacements" => 2, "line_ending" => "crlf"}} =
             EditFile.call(
               %{
                 "path" => path,
                 "snapshot" => snap,
                 "edits" => [
                   %{"old_string" => "alpha = 1", "new_string" => "alpha = 10"},
                   %{"old_string" => "gamma = 3", "new_string" => "gamma = 30"}
                 ]
               },
               ctx,
               deadline
             )

    assert File.read!(path) == "alpha = 10\r\nbeta = 2\r\ngamma = 30\r\n"
  end

  test "edit_file multi-hunk rolls back atomically when a later hunk fails" do
    wt = tmp_worktree()
    path = Path.join(wt, "atomic.txt")
    original = "one\ntwo\nthree\n"
    File.write!(path, original)

    {ctx, deadline} = make_context(wt)
    assert {:ok, %{"snapshot" => snap}} = ReadFile.call(%{"path" => path}, ctx, deadline)

    assert {:error, :not_found} =
             EditFile.call(
               %{
                 "path" => path,
                 "snapshot" => snap,
                 "edits" => [
                   %{"old_string" => "one", "new_string" => "ONE"},
                   %{"old_string" => "does_not_exist", "new_string" => "FAIL"}
                 ]
               },
               ctx,
               deadline
             )

    assert File.read!(path) == original
  end

  test "edit_file on a >256 KiB file preserves every untouched byte in the tail" do
    wt = tmp_worktree()
    path = Path.join(wt, "large.txt")
    head = "HEADER_MARKER\n"
    tail = String.duplicate("0123456789abcdef\n", 18_000)
    original = head <> tail
    assert byte_size(original) > 256 * 1024

    File.write!(path, original)
    {ctx, deadline} = make_context(wt)
    assert {:ok, %{"snapshot" => snap}} = ReadFile.call(%{"path" => path}, ctx, deadline)
    assert snap == Lines.snapshot_tag(original)

    assert {:ok, _} =
             EditFile.call(
               %{
                 "path" => path,
                 "snapshot" => snap,
                 "old_string" => "HEADER_MARKER",
                 "new_string" => "UPDATED_MARKER"
               },
               ctx,
               deadline
             )

    assert File.read!(path) == "UPDATED_MARKER\n" <> tail
  end

  test "shell supports cross-platform output_mode tail, head_tail, and post-redaction filter" do
    wt = tmp_worktree()
    secret = "ghp_" <> String.duplicate("X", 36)
    {ctx, deadline} = make_context(wt)

    erl_code =
      "io:format(\"START_LINE~n\"), " <>
        "lists:foreach(fun(I) -> io:format(\"noise_line_~B~n\", [I]) end, lists:seq(1, 200)), " <>
        "io:format(\"FAILED: important assertion~n\"), " <>
        "io:format(\"secret_leak: ~s~s~n\", [\"ghp_\", lists:duplicate(36, $X)]), " <>
        "io:format(\"END_MARKER~n\"), init:stop()."

    assert {:ok, %{"exit_code" => 0, "output" => tail_out, "truncated" => true}} =
             Shell.call(
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", erl_code],
                 "cwd" => wt,
                 "max_output_bytes" => 256,
                 "output_mode" => "tail"
               },
               ctx,
               deadline
             )

    assert tail_out =~ "END_MARKER"
    refute tail_out =~ "START_LINE"
    refute tail_out =~ secret

    assert {:ok, %{"exit_code" => 0, "output" => ht_out, "truncated" => true}} =
             Shell.call(
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", erl_code],
                 "cwd" => wt,
                 "max_output_bytes" => 256,
                 "output_mode" => "head_tail"
               },
               ctx,
               deadline
             )

    assert ht_out =~ "START_LINE"
    assert ht_out =~ "END_MARKER"

    assert {:ok, %{"exit_code" => 0, "output" => filtered_out}} =
             Shell.call(
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", erl_code],
                 "cwd" => wt,
                 "filter" => "failed"
               },
               ctx,
               deadline
             )

    assert filtered_out =~ "FAILED: important assertion"
    refute filtered_out =~ "noise_line_1"
    refute filtered_out =~ secret
  end
end
