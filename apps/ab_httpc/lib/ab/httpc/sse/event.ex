defmodule AB.HTTPC.SSE.Event do
  @moduledoc """
  Represents a single Server-Sent Events (SSE) event parsed from an event stream.

  Follows the WHATWG SSE specification:

    * `:event` - event type string, defaulting to `"message"` when omitted or empty.
    * `:data` - payload string with multiple `data:` lines joined by `"\\n"`.
    * `:id` - last event ID string, or `nil`.
    * `:retry` - server-suggested reconnect delay in milliseconds when present on
      this event, or `nil`.

  JSON decoding delegates to `AB.Data.JSON`.
  """

  alias AB.Data.JSON

  @type t :: %__MODULE__{
          event: String.t(),
          data: String.t(),
          id: String.t() | nil,
          retry: non_neg_integer() | nil
        }

  defstruct event: "message",
            data: "",
            id: nil,
            retry: nil

  @doc """
  Returns `true` when the SSE event has type `"error"`, such as an error event
  emitted by an API after returning HTTP 200.
  """
  @spec error?(t()) :: boolean()
  def error?(%__MODULE__{event: "error"}), do: true
  def error?(%__MODULE__{}), do: false

  @doc """
  Returns `true` when the event payload is the `"[DONE]"` end-of-stream marker
  used by OpenAI-compatible SSE endpoints.
  """
  @spec done_sentinel?(t()) :: boolean()
  def done_sentinel?(%__MODULE__{data: data}), do: String.trim(data) == "[DONE]"

  @doc "Decodes the event `:data` payload as JSON via `AB.Data.JSON.decode/2`."
  @spec decode_json(t(), [JSON.decode_option()]) :: {:ok, term()} | {:error, JSON.decode_error()}
  def decode_json(%__MODULE__{data: data}, opts \\ []) do
    JSON.decode(data, opts)
  end

  @doc "Decodes the event `:data` payload as a JSON object via `AB.Data.JSON.decode_object/2`."
  @spec decode_json_object(t(), [JSON.decode_option()]) ::
          {:ok, map()} | {:error, JSON.decode_error()}
  def decode_json_object(%__MODULE__{data: data}, opts \\ []) do
    JSON.decode_object(data, opts)
  end
end
