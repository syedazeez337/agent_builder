defmodule AB.HTTPC.Response do
  @moduledoc """
  HTTP response struct returned by `AB.HTTPC.request/2`.

  Headers are stored as a map of lowercased header names to lists of string
  values. JSON body decoding delegates to `AB.Data.JSON`.
  """

  alias AB.Data.JSON
  alias AB.HTTPC.Retry
  alias AB.Observe.Clock

  @type headers :: %{optional(String.t()) => [String.t()]}

  @type t :: %__MODULE__{
          status: pos_integer(),
          headers: headers(),
          body: binary(),
          trailers: headers(),
          attempts: pos_integer(),
          duration_ms: non_neg_integer()
        }

  @enforce_keys [:status]
  defstruct [
    :status,
    headers: %{},
    body: "",
    trailers: %{},
    attempts: 1,
    duration_ms: 0
  ]

  @doc "Returns `true` when the response status is in `200..299`."
  @spec ok?(t()) :: boolean()
  def ok?(%__MODULE__{status: status}), do: status in 200..299

  @doc "Returns all header values for `name` (case-insensitive)."
  @spec get_header(t(), String.t()) :: [String.t()]
  def get_header(%__MODULE__{headers: headers}, name) when is_binary(name) do
    Map.get(headers, String.downcase(name), [])
  end

  @doc "Returns the first header value for `name` (case-insensitive), or `nil`."
  @spec get_header_value(t(), String.t()) :: String.t() | nil
  def get_header_value(%__MODULE__{} = response, name) when is_binary(name) do
    case get_header(response, name) do
      [first | _] -> first
      [] -> nil
    end
  end

  @doc "Decodes the response body as JSON via `AB.Data.JSON.decode/2`."
  @spec json(t(), [JSON.decode_option()]) :: {:ok, term()} | {:error, JSON.decode_error()}
  def json(%__MODULE__{body: body}, opts \\ []) do
    JSON.decode(body, opts)
  end

  @doc "Decodes the response body as a JSON object via `AB.Data.JSON.decode_object/2`."
  @spec json_object(t(), [JSON.decode_option()]) :: {:ok, map()} | {:error, JSON.decode_error()}
  def json_object(%__MODULE__{body: body}, opts \\ []) do
    JSON.decode_object(body, opts)
  end

  @doc "Parses the `Retry-After` response header into milliseconds, or returns `nil`."
  @spec retry_after_ms(t(), Clock.t()) :: non_neg_integer() | nil
  def retry_after_ms(%__MODULE__{headers: headers}, clock \\ Clock.system()) do
    Retry.parse_retry_after(headers, clock)
  end
end
