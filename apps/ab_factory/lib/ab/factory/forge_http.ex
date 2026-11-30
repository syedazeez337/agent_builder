defmodule AB.Factory.ForgeHTTP do
  @moduledoc """
  Forge transport that lets factory recovery retain the matching PR number
  while Forge owns request construction, pagination and rate limits.
  """

  @behaviour AB.HTTPC
  alias AB.HTTPC.Response

  @capture {__MODULE__, :capture}

  @doc "Captures distinct positive PR numbers selected from successful list responses."
  @spec capture(String.t(), (term() -> pos_integer() | nil), (-> term())) ::
          {term(), [pos_integer()]}
  def capture(path, select, fun) do
    previous = Process.put(@capture, {path, select, []})

    try do
      result = fun.()
      {^path, ^select, numbers} = Process.get(@capture)
      {result, numbers}
    after
      if previous, do: Process.put(@capture, previous), else: Process.delete(@capture)
    end
  end

  @impl AB.HTTPC
  @doc "Performs a buffered request through the configured HTTP client."
  @spec request(AB.HTTPC.Request.t() | keyword(), keyword()) ::
          {:ok, Response.t()} | {:error, AB.HTTPC.Error.t()}
  def request(request, opts) do
    result = AB.HTTPC.request(request, opts)
    capture_response(request, result)
    result
  end

  @impl AB.HTTPC
  @doc "Delegates raw response streaming to the HTTP client."
  @spec stream(AB.HTTPC.Request.t() | keyword(), keyword()) ::
          {:ok, AB.HTTPC.Stream.t()} | {:error, AB.HTTPC.Error.t()}
  defdelegate stream(request, opts), to: AB.HTTPC

  @impl AB.HTTPC
  @doc "Delegates SSE streaming to the HTTP client."
  @spec stream_sse(AB.HTTPC.Request.t() | keyword(), keyword()) ::
          {:ok, AB.HTTPC.Stream.t()} | {:error, AB.HTTPC.Error.t()}
  defdelegate stream_sse(request, opts), to: AB.HTTPC

  defp capture_response(request, {:ok, %Response{status: 200} = response})
       when is_list(request) do
    with {path, select, numbers} <- Process.get(@capture),
         :get <- request[:method],
         %URI{path: ^path} <- URI.parse(request[:url]),
         {:ok, rows} when is_list(rows) <- Response.json(response) do
      # One match is enough. Retain at most two to detect a conflicting match.
      matches = rows |> Stream.map(select) |> Stream.reject(&is_nil/1)
      next = numbers |> Stream.concat(matches) |> Stream.uniq() |> Enum.take(2)
      Process.put(@capture, {path, select, next})
    end
  end

  defp capture_response(_, _), do: :ok
end
