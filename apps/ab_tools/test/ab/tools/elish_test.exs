defmodule AB.Tools.ElishTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias AB.Data.ID
  alias AB.Observe.Clock
  alias AB.Tools.{Context, Elish, FileCache, Policy}
  alias AB.Tools.Elish.Parser
  alias AB.Tools.Policy.Actor

  defp make_context(worktree, creds \\ %{}) do
    {:ok, role} =
      Policy.new_role(
        name: :elish_test,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree],
        allowed_credentials: Map.keys(creds)
      )

    actor = %Actor{id: "elish-test-#{System.unique_integer([:positive])}", role: role}
    {:ok, run_id} = ID.new("run")

    {:ok, ctx} =
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: worktree,
        clock: Clock.system(),
        credentials: creds
      )

    ctx
  end

  describe "Parser property tests (W9)" do
    property "never crashes on arbitrary strings and returns {:ok, {:chain, _}} or :fallback" do
      check all(input <- StreamData.string(:printable, max_length: 120)) do
        case Parser.parse(input) do
          {:ok, {:chain, steps}} -> assert is_list(steps) and steps != []
          :fallback -> assert true
        end
      end
    end

    test "rejects unsupported shell constructs cleanly" do
      assert :fallback = Parser.parse("for i in 1 2; do echo $i; done")
      assert :fallback = Parser.parse("echo $(whoami)")
      assert :fallback = Parser.parse("echo $HOME")
      assert :fallback = Parser.parse("if true; then echo hi; fi")
      assert :fallback = Parser.parse("echo 'unterminated")
    end
  end

  describe "In-process builtins and streaming pipelines" do
    @tag :tmp_dir
    test "executes file, search, text, json, and pipeline commands purely in-process", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "alpha.txt"), "zebra\napple\nbanana\napple\n")
      File.write!(Path.join(dir, "beta.txt"), "def hello(x):\n    return x + 1\n")
      File.write!(Path.join(dir, "data.json"), ~s({"name":"elish","items":[{"id":1},{"id":2}]}))
      ctx = make_context(dir, %{model_api: "super-secret-token-999"})

      # sort | uniq -c | sort -rn
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => out}} =
               Elish.run("cat alpha.txt | sort | uniq -c | sort -rn | head -n 1", dir, ctx)

      assert out =~ "2 apple"

      # rg + counts
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => rg_out}} =
               Elish.run("rg --counts apple .", dir, ctx)

      assert rg_out =~ "alpha.txt:2"

      # fd | xargs wc -l
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => wc_out}} =
               Elish.run("fd -e txt . | xargs wc -l", dir, ctx)

      assert wc_out =~ "alpha.txt"
      assert wc_out =~ "beta.txt"
      assert wc_out =~ "total"

      # jq
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => jq_out}} =
               Elish.run("jq -r '.items[].id' data.json", dir, ctx)

      assert jq_out == "1\n2\n"

      # slice
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => slice_out}} =
               Elish.run("slice alpha.txt:2-3", dir, ctx)

      assert slice_out =~ "2: apple"
      assert slice_out =~ "3: banana"

      # sed + tr + cut
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => sed_out}} =
               Elish.run("echo 'a:b:c' | cut -d: -f2 | tr '[:lower:]' '[:upper:]'", dir, ctx)

      assert sed_out == "B\n"

      # boolean chain && and ||
      assert {:ok, %{"exit_code" => 0, "tier" => "builtin", "output" => chain_out}} =
               Elish.run("false || echo recovered && echo ok", dir, ctx)

      assert chain_out == "recovered\nok\n"

      # credential in input is rejected
      assert {:error, :credential_in_input} =
               Elish.run("echo super-secret-token-999", dir, ctx)

      # secret inside file is redacted
      File.write!(Path.join(dir, "leak.txt"), "token=super-secret-token-999\n")

      assert {:ok, %{"exit_code" => 0, "output" => redacted}} =
               Elish.run("cat leak.txt", dir, ctx)

      refute redacted =~ "super-secret-token-999"
    end

    @tag :tmp_dir
    test "writes invalidate FileCache immediately (zero stale reads)", %{tmp_dir: dir} do
      path = Path.join(dir, "mutable.txt")
      File.write!(path, "version-1\n")
      ctx = make_context(dir)

      assert {:ok, %{"output" => "version-1\n"}} = Elish.run("cat mutable.txt", dir, ctx)

      # Overwrite via redirect -> must invalidate FileCache immediately
      assert {:ok, %{"exit_code" => 0}} = Elish.run("echo version-2 > mutable.txt", dir, ctx)
      assert {:ok, %{"output" => "version-2\n"}} = Elish.run("cat mutable.txt", dir, ctx)
    end
  end

  describe "FileCache singleflight coalescing (W8)" do
    test "coalesces concurrent cold directory loads into a single execution" do
      FileCache.clear()
      counter = :atomics.new(1, signed: true)
      key = {:test_sf, System.unique_integer([:positive])}

      tasks =
        for _ <- 1..12 do
          Task.async(fn ->
            FileCache.fetch_dir(key, fn ->
              :atomics.add(counter, 1, 1)

              receive do
              after
                40 -> {:ok, ["a.ex", "b.ex"], false}
              end
            end)
          end)
        end

      results = Task.await_many(tasks, 5_000)
      assert Enum.all?(results, &(&1 == {:ok, ["a.ex", "b.ex"], false}))
      assert :atomics.get(counter, 1) == 1
    end
  end

  describe "run_batch parallel & DAG execution" do
    @tag :tmp_dir
    test "runs parallel cmds, DAG after dependencies with $OUT substitution, and detects cycles",
         %{
           tmp_dir: dir
         } do
      ctx = make_context(dir)

      # Shorthand parallel cmds
      assert {:ok, %{"ok" => true, "count" => 3, "results" => res}} =
               Elish.run_batch(["echo one", "echo two", "echo three"], dir, ctx)

      assert Enum.map(res, &String.trim(&1["output"])) == ["one", "two", "three"]

      # DAG with $OUT_<id> substitution
      jobs = [
        %{"id" => "first", "cmd" => "echo hello"},
        %{"id" => "second", "cmd" => "echo $OUT_first-world", "after" => ["first"]}
      ]

      assert {:ok, %{"ok" => true, "results" => [r1, r2]}} = Elish.run_batch(jobs, dir, ctx)
      assert String.trim(r1["output"]) == "hello"
      assert String.trim(r2["output"]) == "hello-world"

      # Cycle detection
      cyclic = [
        %{"id" => "a", "cmd" => "echo a", "after" => ["b"]},
        %{"id" => "b", "cmd" => "echo b", "after" => ["a"]}
      ]

      assert {:error, :cyclic_job_dag} = Elish.run_batch(cyclic, dir, ctx)
    end
  end

  describe "large-file grep memory safety (gcode-to-text OOM regression)" do
    @tag :tmp_dir
    test "grep -n on a 100,000-line file succeeds under tight max_heap_size without OOM", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "large.gcode")

      lines =
        for i <- 1..100_000 do
          cond do
            i == 500 -> "M486 S0 ; object start\n"
            i == 99_500 -> "M486 S1 ; object end\n"
            true -> "G1 X10.123 Y20.456 E0.01\n"
          end
        end

      File.write!(path, lines)
      ctx = make_context(dir)

      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:max_heap_size, %{size: 2_000_000, kill: true, error_logger: false})
          res1 = Elish.run("grep -n M486 large.gcode", dir, ctx)
          res2 = Elish.run("grep -n G1 large.gcode", dir, ctx)
          send(parent, {:done, res1, res2})
        end)

      assert_receive {:done, {:ok, r1}, {:ok, r2}}, 10_000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      assert r1["exit_code"] == 0
      assert r1["output"] =~ "large.gcode:500:M486 S0 ; object start"
      assert r1["output"] =~ "large.gcode:99500:M486 S1 ; object end"

      # Match-almost-everything query is output-capped and must not OOM.
      assert r2["exit_code"] == 0
      assert byte_size(r2["output"]) > 0
    end
  end
end
