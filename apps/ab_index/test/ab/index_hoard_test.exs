defmodule AB.Index.HoardTest do
  use ExUnit.Case, async: false

  alias AB.Index.Hoard

  setup do
    Hoard.reset()

    tmp1 = Path.join(System.tmp_dir!(), "ab_hoard_a_#{System.unique_integer([:positive])}")
    tmp2 = Path.join(System.tmp_dir!(), "ab_hoard_b_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp1, "lib"))
    File.mkdir_p!(Path.join(tmp2, "lib"))

    File.write!(Path.join(tmp1, "lib/retry.ex"), """
    defmodule Recipes.Retry do
      @doc "Exponential backoff retry helper."
      def with_backoff(fun, attempts), do: fun.(attempts)
    end
    """)

    File.write!(Path.join(tmp2, "lib/sse.ex"), """
    defmodule Recipes.SSE do
      @doc "Streaming SSE frame parser."
      def parse_chunk(bin), do: bin
    end
    """)

    on_exit(fn ->
      Hoard.reset()
      File.rm_rf(tmp1)
      File.rm_rf(tmp2)
    end)

    {:ok, tmp1: tmp1, tmp2: tmp2}
  end

  test "#126: registers reference repos, searches across hoard with tag/repo filters, and unregisters cleanly",
       %{tmp1: tmp1, tmp2: tmp2} do
    {:ok, s1} =
      Hoard.register("recipes-net", tmp1, tags: ["resilience"], description: "Retry recipes")

    {:ok, s2} =
      Hoard.register("recipes-http", tmp2, tags: ["http", "sse"], description: "SSE recipes")

    assert s1.file_count == 1
    assert s2.file_count == 1
    assert length(Hoard.list()) == 2

    hits = Hoard.search("exponential backoff")

    assert [%{repo_id: "recipes-net", component: %{id: "Recipes.Retry.with_backoff/2"}} | _] =
             hits

    tag_hits = Hoard.search("frame parser", tag: "sse")

    assert [%{repo_id: "recipes-http", component: %{id: "Recipes.SSE.parse_chunk/1"}} | _] =
             tag_hits

    assert [] == Hoard.search("frame parser", tag: "resilience")
    assert :ok = Hoard.unregister("recipes-net")
    assert length(Hoard.list()) == 1
  end
end
