defmodule AB.Tools.Native.ZeroErrorTest do
  use ExUnit.Case, async: true

  alias AB.Tools.{Context, Policy}
  alias AB.Tools.Native.{EditFile, Hashline, Lines, Shell}
  alias AB.Tools.Tool.Entry

  defp tmp_worktree do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ab_zero_err_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp make_context(worktree) do
    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree]
      )

    {:ok, actor} = Policy.new_actor("zero-err-test", role)
    {:ok, ctx} = Context.new(run_id: AB.Data.ID.new!(), actor: actor, worktree: worktree)
    deadline = System.monotonic_time(:millisecond) + 30_000
    {ctx, deadline}
  end

  describe "Lines 6-level safe fuzzy cascade (#140)" do
    test "IndentationFlexible matches dedented block and re-indents replacement" do
      src = "def foo():\n    if True:\n        x = 1\n        return x\n"
      old_str = "if True:\n    x = 1\n    return x"
      new_str = "if True:\n    x = 2\n    return x"

      assert {:ok, updated, 1} = Lines.replace_string(src, old_str, new_str, false)
      assert updated == "def foo():\n    if True:\n        x = 2\n        return x\n"
    end

    test "strips accidental hashline prefixes copied into old_string" do
      src = "alpha\nbeta\ngamma\n"
      h2 = Hashline.line_hash("beta")
      old_str = "2:#{h2}| beta"

      assert {:ok, updated, 1} = Lines.replace_string(src, old_str, "BETA", false)
      assert updated == "alpha\nBETA\ngamma\n"
    end

    test "SafeBlockAnchor requires >= 0.85 middle similarity and rejects dissimilar blocks" do
      src = "start()\n  completely_different_body_line()\nfinish()\n"
      old_str = "start()\n  expected_original_logic()\nfinish()"

      assert {:error, :not_found} =
               Lines.replace_string(src, old_str, "start()\n  new()\nfinish()", false)
    end

    test "rejects ambiguous fuzzy matches instead of silently corrupting" do
      src = "  x = 1\n  y = 2\n    x = 1\n"
      assert {:error, :ambiguous_match} = Lines.replace_string(src, "x = 1", "x = 2", false)
    end
  end

  describe "EditFile lenient mode + single-line anchors (#140)" do
    test "accepts old_string + new_string even with optional start_line hint" do
      wt = tmp_worktree()
      path = Path.join(wt, "sample.py")
      File.write!(path, "a = 1\nb = 2\n")
      {ctx, deadline} = make_context(wt)

      assert {:ok, _} =
               EditFile.call(
                 %{
                   "path" => path,
                   "start_line" => 2,
                   "old_string" => "b = 2",
                   "new_string" => "b = 20"
                 },
                 ctx,
                 deadline
               )

      assert File.read!(path) == "a = 1\nb = 20\n"
    end

    test "accepts single-line start_anchor without end_anchor" do
      wt = tmp_worktree()
      path = Path.join(wt, "sample.txt")
      File.write!(path, "one\ntwo\nthree\n")
      {ctx, deadline} = make_context(wt)
      h2 = Hashline.line_hash("two")

      assert {:ok, _} =
               EditFile.call(
                 %{
                   "path" => path,
                   "start_anchor" => "2:#{h2}",
                   "new_string" => "TWO"
                 },
                 ctx,
                 deadline
               )

      assert File.read!(path) == "one\nTWO\nthree\n"
    end
  end

  describe "Policy optional cwd defaulting (#140)" do
    test "defaults omitted cwd to worktree when within path_scopes" do
      wt = tmp_worktree()
      {:ok, role} = Policy.role(:worker, allowed_effects: [:shell], path_scopes: [wt])
      {:ok, actor} = Policy.new_actor("a1", role)

      entry = %Entry{
        name: "shell",
        module: Shell,
        description: "shell",
        raw_input_schema: %{},
        input_schema: nil,
        effect_class: :shell,
        path_fields: ["cwd"],
        untrusted_output?: true
      }

      assert {:ok, %{"command" => "echo", "cwd" => resolved}} =
               Policy.authorize_input(actor, entry, %{"command" => "echo"}, wt)

      {:ok, norm_wt} = AB.Platform.Path.normalize(wt)
      assert String.downcase(resolved) == String.downcase(norm_wt)
    end
  end

  describe "Shell actionable rejection for spaces/operators (#141)" do
    test "returns command_must_be_executable_name when command contains spaces or &&" do
      wt = tmp_worktree()
      {ctx, deadline} = make_context(wt)

      assert {:error, :command_must_be_executable_name} =
               Shell.call(%{"command" => "pytest tests/ && ruff check"}, ctx, deadline)
    end
  end
end
