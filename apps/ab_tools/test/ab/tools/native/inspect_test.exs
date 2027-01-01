defmodule AB.Tools.Native.InspectTest do
  use ExUnit.Case, async: false

  alias AB.Index.Store
  alias AB.Tools.{Context, Policy}
  alias AB.Tools.Native.{CreateFile, EditFile, Inspect}

  @moduletag :tmp_dir

  defp make_context(worktree) do
    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["inspect", "edit_file", "create_file", "read_file"],
        allowed_effects: [:read, :write],
        path_scopes: [worktree]
      )

    {:ok, actor} = Policy.new_actor("inspect-actor", role)

    {:ok, ctx} =
      Context.new(
        run_id: AB.Data.ID.new!(),
        actor: actor,
        worktree: worktree
      )

    ctx
  end

  test "returns definitions, outlines, references, and BM25 search from ETS generation handle", %{
    tmp_dir: root
  } do
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(Path.join(root, "lib/math.ex"), """
    defmodule Demo.Math do
      def add(a, b), do: a + b
      def double_add(a, b), do: add(a, b) * 2
    end
    """)

    ctx = make_context(root)
    deadline = System.monotonic_time(:millisecond) + 10_000

    # Definitions
    assert {:ok, defs} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "add"}, ctx, deadline)

    assert defs["generation"] >= 1
    assert defs["count"] >= 1
    assert Enum.any?(defs["results"], &(&1["name"] == "add" and &1["path"] == "lib/math.ex"))

    # Outline
    assert {:ok, outline} =
             Inspect.call(%{"mode" => "outline", "path" => "lib/math.ex"}, ctx, deadline)

    names = Enum.map(outline["results"], & &1["name"])
    assert "add" in names
    assert "double_add" in names

    # References / callers
    assert {:ok, refs} =
             Inspect.call(%{"mode" => "references", "symbol" => "add"}, ctx, deadline)

    assert Enum.any?(refs["callers"], &String.contains?(&1, "double_add"))

    # BM25 Search
    assert {:ok, hits} =
             Inspect.call(%{"mode" => "search", "query" => "double_add"}, ctx, deadline)

    assert hits["count"] >= 1
    assert Enum.any?(hits["results"], &(&1["name"] == "double_add"))

    # Warm ETS handle query latency should be well under 10 ms.
    t0 = System.monotonic_time(:microsecond)
    assert {:ok, _} = Inspect.call(%{"mode" => "definitions", "symbol" => "add"}, ctx, deadline)
    elapsed_us = System.monotonic_time(:microsecond) - t0
    assert elapsed_us < 10_000
  end

  test "read-after-write consistency: EditFile and CreateFile immediately bump generation", %{
    tmp_dir: root
  } do
    File.mkdir_p!(Path.join(root, "lib"))
    math_path = Path.join(root, "lib/calc.ex")

    File.write!(math_path, """
    defmodule Demo.Calc do
      def old_fn(x), do: x
    end
    """)

    ctx = make_context(root)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:ok, before} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "old_fn"}, ctx, deadline)

    gen1 = before["generation"]
    assert before["count"] == 1

    # Edit via EditFile tool -> must immediately invalidate and refresh AB.Index.Store.
    assert {:ok, _} =
             EditFile.call(
               %{
                 "path" => math_path,
                 "old_string" => "def old_fn(x), do: x",
                 "new_string" => "def renamed_fn(x), do: x + 1"
               },
               ctx,
               deadline
             )

    assert {:ok, after_edit} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "renamed_fn"}, ctx, deadline)

    assert after_edit["generation"] > gen1
    assert after_edit["count"] == 1

    assert {:ok, gone} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "old_fn"}, ctx, deadline)

    assert gone["count"] == 0

    # CreateFile also immediately updates the index.
    assert {:ok, _} =
             CreateFile.call(
               %{
                 "path" => Path.join(root, "lib/fresh.ex"),
                 "content" => "defmodule Demo.Fresh do\n  def brand_new(), do: :ok\nend\n"
               },
               ctx,
               deadline
             )

    assert {:ok, created} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "brand_new"}, ctx, deadline)

    assert created["count"] == 1
    assert created["generation"] > after_edit["generation"]
  end

  test "W1 fault isolation: killing AB.Index.Store mid-run never crashes caller and recovers", %{
    tmp_dir: root
  } do
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(
      Path.join(root, "lib/resilient.ex"),
      "defmodule R do\n  def ping, do: :pong\nend\n"
    )

    ctx = make_context(root)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:ok, res1} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "ping"}, ctx, deadline)

    assert res1["count"] == 1

    {:ok, norm_root} = AB.Platform.Path.normalize(root)
    repo_id = Store.repo_id_for_root(norm_root)
    [{store_pid, _}] = Registry.lookup(AB.Index.Registry, repo_id)
    mon = Process.monitor(store_pid)

    Process.exit(store_pid, :kill)
    assert_receive {:DOWN, ^mon, :process, ^store_pid, :killed}, 2_000

    # Caller is completely unaffected and next inspect call rebuilds transparently.
    assert {:ok, res2} =
             Inspect.call(%{"mode" => "definitions", "symbol" => "ping"}, ctx, deadline)

    assert res2["count"] == 1
  end
end
