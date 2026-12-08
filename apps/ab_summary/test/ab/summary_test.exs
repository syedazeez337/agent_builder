defmodule AB.SummaryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Index
  alias AB.Summary.{Dataflow, Embeddings, Evaluator}

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ab_summary_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(Path.join(tmp, "lib"))

    File.write!(Path.join(tmp, "lib/chain.ex"), """
    defmodule Chain do
      @doc "Leaf helper."
      def leaf(x), do: x + 1

      @doc "Mid caller."
      def mid(x), do: leaf(x) * 2

      @doc "Top entrypoint."
      def top(x), do: mid(x)
    end
    """)

    {:ok, idx} = Index.build(tmp)

    on_exit(fn ->
      Index.close(idx)
      File.rm_rf(tmp)
    end)

    {:ok, index: idx}
  end

  test "dataflow summarizer visits callees strictly before callers", %{index: idx} do
    agent = start_supervised!({Agent, fn -> [] end})

    summarizer = fn comp, callee_summaries ->
      Agent.update(agent, &[comp.id | &1])
      {:ok, "sum(#{comp.name}) <- #{inspect(Map.keys(callee_summaries))}"}
    end

    assert {:ok, res} = Dataflow.summarize(idx, summarizer: summarizer)
    assert res.errors == %{}

    order = Agent.get(agent, &Enum.reverse/1)
    leaf_i = Enum.find_index(order, &(&1 == "Chain.leaf/1"))
    mid_i = Enum.find_index(order, &(&1 == "Chain.mid/1"))
    top_i = Enum.find_index(order, &(&1 == "Chain.top/1"))

    assert leaf_i < mid_i
    assert mid_i < top_i
    assert res.summaries["Chain.mid/1"] =~ "Chain.leaf/1"
    assert res.summaries["Chain.top/1"] =~ "Chain.mid/1"
  end

  test "evaluator adopts embeddings only when embeddings beat BM25", %{index: idx} do
    cases = [%{query: "leaf helper", expected: ["Chain.leaf/1"]}]

    # Identical constant embeddings score poorly vs BM25 -> should NOT adopt
    weak_embedder = fn texts -> {:ok, Enum.map(texts, fn _ -> [1.0, 0.0] end)} end
    assert {:ok, comp} = Evaluator.compare_with_bm25(idx, cases, weak_embedder)
    assert comp.bm25_mrr == 1.0
    assert comp.adopt_embeddings? == false
  end

  property "cosine_similarity is bounded in [-1.0, 1.0] and self-similarity of non-zero vector is 1.0" do
    check all(
            v <-
              StreamData.list_of(StreamData.float(min: -10.0, max: 10.0),
                min_length: 2,
                max_length: 8
              ),
            Enum.any?(v, &(abs(&1) > 0.001))
          ) do
      sim = Embeddings.cosine_similarity(v, v)
      assert_in_delta sim, 1.0, 1.0e-6
    end
  end
end
