defmodule AB.Index.BM25 do
  @moduledoc """
  Pure-Elixir Okapi BM25 full-text search index over indexed code components.

  Splits camelCase, PascalCase, snake_case, and symbol punctuation so both
  exact identifiers (`quuxchecksum`) and sub-tokens match accurately.
  """

  alias AB.Index.Component

  @k1 1.5
  @b 0.75

  @type t :: %__MODULE__{
          doc_count: non_neg_integer(),
          avg_doc_len: float(),
          doc_lengths: %{String.t() => non_neg_integer()},
          postings: %{String.t() => [{String.t(), pos_integer()}]}
        }

  defstruct doc_count: 0, avg_doc_len: 0.0, doc_lengths: %{}, postings: %{}

  @doc "Builds a BM25 index from a map or enumerable of `Component.t()`."
  @spec build(Enumerable.t()) :: t()
  def build(components) do
    {doc_count, total_len, doc_lengths, postings} =
      Enum.reduce(components, {0, 0, %{}, %{}}, fn %Component{} = comp,
                                                   {count, len_acc, lengths, post_acc} ->
        tokens = component_tokens(comp)
        doc_len = length(tokens)
        freqs = Enum.frequencies(tokens)

        next_postings =
          Enum.reduce(freqs, post_acc, fn {term, tf}, p_acc ->
            Map.update(p_acc, term, [{comp.id, tf}], &[{comp.id, tf} | &1])
          end)

        {count + 1, len_acc + doc_len, Map.put(lengths, comp.id, doc_len), next_postings}
      end)

    avg_len = if doc_count > 0, do: total_len / doc_count, else: 0.0

    %__MODULE__{
      doc_count: doc_count,
      avg_doc_len: avg_len,
      doc_lengths: doc_lengths,
      postings: postings
    }
  end

  @doc """
  Searches the BM25 index for `query` and returns `[{component_id, score}]`
  sorted by descending score (ties broken deterministically by ID).
  """
  @spec search(t(), String.t(), keyword()) :: [{String.t(), float()}]
  def search(index, query, opts \\ [])
  def search(%__MODULE__{doc_count: 0}, _query, _opts), do: []

  def search(%__MODULE__{} = index, query, opts) when is_binary(query) do
    limit = Keyword.get(opts, :limit, 50)
    query_terms = query |> tokenize() |> Enum.uniq()

    if query_terms == [] do
      []
    else
      n = index.doc_count
      avgdl = max(index.avg_doc_len, 1.0)

      scores =
        Enum.reduce(query_terms, %{}, fn term, acc ->
          case Map.get(index.postings, term) do
            nil ->
              acc

            posting_list ->
              df = length(posting_list)
              idf = :math.log((n - df + 0.5) / (df + 0.5) + 1.0)

              Enum.reduce(posting_list, acc, fn {doc_id, tf}, inner ->
                dl = Map.get(index.doc_lengths, doc_id, 1)
                denom = tf + @k1 * (1.0 - @b + @b * (dl / avgdl))
                score = idf * (tf * (@k1 + 1.0) / denom)
                Map.update(inner, doc_id, score, &(&1 + score))
              end)
          end
        end)

      scores
      |> Enum.sort_by(fn {id, score} -> {-score, id} end)
      |> Enum.take(limit)
    end
  end

  @doc "Tokenizes source/doc/query text into lowercase searchable terms."
  @spec tokenize(String.t()) :: [String.t()]
  def tokenize(text) when is_binary(text) do
    Regex.scan(~r/[A-Za-z0-9_]+/, text)
    |> Enum.flat_map(fn [raw] ->
      lower = String.downcase(raw)
      parts = split_identifier(raw)

      if length(parts) > 1 do
        [lower | parts]
      else
        [lower]
      end
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp component_tokens(%Component{} = comp) do
    text =
      [
        comp.name,
        comp.doc || "",
        comp.spec || "",
        comp.source_text || ""
      ]
      |> Enum.join(" ")

    tokenize(text)
  end

  defp split_identifier(raw) do
    raw
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.split("_", trim: true)
    |> Enum.map(&String.downcase/1)
  end
end
