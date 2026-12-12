defmodule AB.Tools.Native.FastPathTest do
  use ExUnit.Case, async: true

  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Tools.Context
  alias AB.Tools.Native.{Diff, Digest, Gitignore, Outline, Search, Shell}
  alias AB.Tools.Policy
  alias AB.Tools.Policy.Actor

  defp make_context(worktree) do
    {:ok, role} =
      Policy.new_role(
        name: :worker,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree],
        allowed_credentials: [:model_api]
      )

    actor = %Actor{id: "test-actor", role: role}
    {:ok, run_id} = ID.new("run")

    {:ok, ctx} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: worktree,
        clock: Clock.system(),
        credentials: %{model_api: "sk-secret-token-99999"}
      )

    ctx
  end

  defp deadline(ms \\ 15_000), do: System.monotonic_time(:millisecond) + ms

  describe "Gitignore" do
    test "parses comments, wildcards, directory-only rules, and negation" do
      rules =
        Gitignore.parse("""
        # Comment
        _build/
        *.log
        !important.log
        deps/**
        /root_only.txt
        """)

      assert Gitignore.ignored?(rules, "_build", true)
      refute Gitignore.ignored?(rules, "_build", false)
      assert Gitignore.ignored?(rules, "debug.log", false)
      assert Gitignore.ignored?(rules, "sub/debug.log", false)
      refute Gitignore.ignored?(rules, "important.log", false)
      assert Gitignore.ignored?(rules, "deps/foo/bar.ex", false)
      assert Gitignore.ignored?(rules, "root_only.txt", false)
      refute Gitignore.ignored?(rules, "nested/root_only.txt", false)
    end
  end

  describe "Search pure-BEAM fast path (#154)" do
    @tag :tmp_dir
    test "respects .gitignore, skips binary extensions, and redacts secrets", %{tmp_dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "ignored_dir/\n*.tmp\n")
      File.mkdir_p!(Path.join(dir, "ignored_dir"))
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "ignored_dir/skip.ex"), "def needle, do: :ignored\n")
      File.write!(Path.join(dir, "scratch.tmp"), "needle\n")
      File.write!(Path.join(dir, "image.png"), "needle\n")

      File.write!(
        Path.join(dir, "lib/app.ex"),
        "defmodule App do\n  def needle, do: \"sk-secret-token-99999\"\nend\n"
      )

      ctx = make_context(dir)

      assert {:ok, %{"mode" => "files", "files" => files}} =
               Search.call(%{"path" => dir}, ctx, deadline())

      assert "lib/app.ex" in files
      refute "ignored_dir/skip.ex" in files
      refute "scratch.tmp" in files

      assert {:ok, %{"mode" => "grep", "matches" => matches}} =
               Search.call(
                 %{"path" => dir, "query" => "needle", "fixed_strings" => true},
                 ctx,
                 deadline()
               )

      assert [%{"path" => "lib/app.ex", "line" => 2, "text" => text}] = matches
      refute String.contains?(text, "sk-secret-token-99999")
    end
  end

  describe "Outline and Diff (#154)" do
    @tag :tmp_dir
    test "outline extracts line-numbered structural symbols", %{tmp_dir: dir} do
      file = Path.join(dir, "sample.ex")

      File.write!(file, """
      defmodule Sample do
        @spec hello(String.t()) :: :ok
        def hello(name), do: name
        defp helper, do: :ok
      end
      """)

      ctx = make_context(dir)

      assert {:ok, %{"total_lines" => 5, "symbols" => symbols}} =
               Outline.call(%{"path" => file}, ctx, deadline())

      lines = Enum.map(symbols, & &1["line"])
      assert 1 in lines
      assert 2 in lines
      assert 3 in lines
      assert 4 in lines
    end

    @tag :tmp_dir
    test "diff computes line differences in-process", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.txt"), "one\ntwo\nthree\n")
      File.write!(Path.join(dir, "b.txt"), "one\nTWO\nthree\nfour\n")
      ctx = make_context(dir)

      assert {:ok, %{"identical" => false, "diff" => diff}} =
               Diff.call(
                 %{"path_a" => Path.join(dir, "a.txt"), "path_b" => Path.join(dir, "b.txt")},
                 ctx,
                 deadline()
               )

      assert diff =~ "-two"
      assert diff =~ "+TWO"
      assert diff =~ "+four"
    end
  end

  describe "Digest and Shell schema (#154)" do
    test "condenses noisy output while preserving errors and collapsing duplicates" do
      repeated = List.duplicate("compiling file...", 80)
      log = Enum.join(repeated ++ ["ERROR: assertion failed on line 42"] ++ repeated, "\n")

      {out, true} = Digest.condense(log, 600)
      assert byte_size(out) <= 600
      assert out =~ "ERROR: assertion failed on line 42"
    end

    test "shell schema includes digest output_mode and batch array" do
      schema = Shell.input_schema()
      assert "digest" in schema["properties"]["output_mode"]["enum"]
      assert schema["properties"]["batch"]["type"] == "array"
    end
  end
end
