defmodule AB.Summary.Embeddings do
  @moduledoc """
  Embeddings behaviour and OpenAI-compatible `/v1/embeddings` client (Rung 25).

  Provides pure-Elixir cosine similarity and vector search so embeddings can be
  evaluated against BM25 on the Rung 19 benchmark before adoption.
  """

  @type vector :: [float()]

  @doc "Embeds a list of text inputs into equal-length float vectors."
  @callback embed([String.t()], keyword()) :: {:ok, [vector()]} | {:error, term()}

  @doc "Computes cosine similarity between two equal-length numeric vectors."
  @spec cosine_similarity(vector(), vector()) :: float()
  def cosine_similarity([], []), do: 0.0

  def cosine_similarity(a, b) when is_list(a) and is_list(b) and length(a) == length(b) do
    {dot, norm_a, norm_b} =
      Enum.zip(a, b)
      |> Enum.reduce({0.0, 0.0, 0.0}, fn {x, y}, {d, na, nb} ->
        xf = x * 1.0
        yf = y * 1.0
        {d + xf * yf, na + xf * xf, nb + yf * yf}
      end)

    denom = :math.sqrt(norm_a) * :math.sqrt(norm_b)
    if denom == 0.0, do: 0.0, else: dot / denom
  end

  @doc "Ranks `{id, vector}` entries against `query_vector` by descending cosine similarity."
  @spec rank(vector(), [{String.t(), vector()}], pos_integer()) :: [{String.t(), float()}]
  def rank(query_vector, corpus, limit \\ 50)
      when is_list(query_vector) and is_list(corpus) and is_integer(limit) and limit > 0 do
    corpus
    |> Enum.map(fn {id, vec} -> {id, cosine_similarity(query_vector, vec)} end)
    |> Enum.sort_by(fn {id, score} -> {-score, id} end)
    |> Enum.take(limit)
  end

  @doc """
  Calls an OpenAI-compatible `/v1/embeddings` endpoint via `AB.HTTPC` with
  explicit timeout and no blind retry on billable POSTs.
  """
  @spec embed_openai([String.t()], keyword()) :: {:ok, [vector()]} | {:error, term()}
  def embed_openai(inputs, opts) when is_list(inputs) and is_list(opts) do
    url = Keyword.fetch!(opts, :url)
    model = Keyword.get(opts, :model, "text-embedding-3-small")
    api_key = Keyword.get(opts, :api_key)
    timeout = Keyword.get(opts, :timeout_ms, 15_000)

    headers =
      [{"content-type", "application/json"}] ++
        if is_binary(api_key) and api_key != "",
          do: [{"authorization", "Bearer " <> api_key}],
          else: []

    body = JSON.encode!(%{"model" => model, "input" => inputs})

    req = %{
      method: :post,
      url: url,
      headers: headers,
      body: body
    }

    case AB.HTTPC.request(req, receive_timeout: timeout) do
      {:ok, %{status: 200, body: resp_body}} ->
        parse_openai_response(resp_body)

      {:ok, %{status: status, body: resp_body}} ->
        {:error, {:http_error, status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_openai_response(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{"data" => items}} when is_list(items) ->
        vectors =
          items
          |> Enum.sort_by(&Map.get(&1, "index", 0))
          |> Enum.map(&Map.fetch!(&1, "embedding"))

        {:ok, vectors}

      {:ok, _other} ->
        {:error, :invalid_embeddings_response}

      {:error, reason} ->
        {:error, {:json_decode_error, reason}}
    end
  rescue
    KeyError -> {:error, :invalid_embeddings_response}
  end
end
