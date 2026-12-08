defmodule AB.Summary.Evaluator do
  @moduledoc """
  Compares an embeddings backend against BM25 on named search queries (Rung 25).
  Embeddings are adopted only when they strictly beat BM25 on recall@k / MRR.
  """

  alias AB.Index
  alias AB.Summary.Embeddings

  @type query_case :: %{query: String.t(), expected: [String.t()]}
  @type comparison :: %{
          bm25_mrr: float(),
          embeddings_mrr: float(),
          adopt_embeddings?: boolean()
        }

  @doc """
  Evaluates BM25 vs `embedder` (`(texts) -> {:ok, [vector]}`) over `cases`
  on `index` and recommends adoption only if `embeddings_mrr > bm25_mrr`.
  """
  @spec compare_with_bm25(
          Index.t(),
          [query_case()],
          ([String.t()] -> {:ok, [Embeddings.vector()]} | {:error, term()})
        ) :: {:ok, comparison()} | {:error, term()}
  def compare_with_bm25(%Index{} = index, cases, embedder)
      when is_list(cases) and is_function(embedder, 1) do
    callables = Index.list_components(index, callable_only: true)
    doc_texts = Enum.map(callables, fn c -> "#{c.name} #{c.doc || ""} #{c.source_text}" end)
    query_texts = Enum.map(cases, & &1.query)

    with {:ok, doc_vecs} <- embedder.(doc_texts),
         {:ok, query_vecs} <- embedder.(query_texts) do
      corpus = Enum.zip(Enum.map(callables, & &1.id), doc_vecs)

      bm25_mrr =
        cases
        |> Enum.map(fn %{query: q, expected: exp} ->
          ranked = index |> Index.search(q, callable_only: true) |> Enum.map(& &1.component.id)
          reciprocal_rank(ranked, exp)
        end)
        |> mean()

      emb_mrr =
        Enum.zip(cases, query_vecs)
        |> Enum.map(fn {%{expected: exp}, qvec} ->
          ranked = Embeddings.rank(qvec, corpus) |> Enum.map(&elem(&1, 0))
          reciprocal_rank(ranked, exp)
        end)
        |> mean()

      {:ok,
       %{
         bm25_mrr: bm25_mrr,
         embeddings_mrr: emb_mrr,
         adopt_embeddings?: emb_mrr > bm25_mrr
       }}
    end
  end

  defp reciprocal_rank(ranked, expected) do
    exp_set = MapSet.new(expected)

    case Enum.find_index(ranked, &MapSet.member?(exp_set, &1)) do
      nil -> 0.0
      idx -> 1.0 / (idx + 1)
    end
  end

  defp mean([]), do: 0.0
  defp mean(list), do: Enum.sum(list) / length(list)
end
