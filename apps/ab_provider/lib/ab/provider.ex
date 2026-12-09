defmodule AB.Provider do
  @moduledoc """
  Contract for one streaming model turn. Call providers from a task when the caller
  must remain responsive. Events are delivered synchronously to apply back-pressure.
  """

  alias AB.Provider.{Error, Request, Result, Usage}

  @typedoc "Tool definition using the input fields from `AB.Data.Contracts`."
  @type tool_definition :: %{
          required(String.t()) => AB.Data.Schema.raw_schema() | String.t()
        }

  @typedoc "Tool call in the `AB.Data.Contracts` envelope."
  @type tool_call :: %{
          required(String.t()) => String.t() | map()
        }

  @type content :: String.t() | tool_call()
  @type message ::
          {:system, String.t()}
          | {:user, String.t()}
          | {:assistant, [content()]}
          | {:tool_result, String.t(), String.t()}

  @type reasoning_effort :: :none | :minimal | :low | :medium | :high | :xhigh | :max
  @type stop_reason ::
          :end_turn | :tool_use | :max_tokens | :stop_sequence | :refusal | :pause_turn | :unknown
  @type index :: non_neg_integer()
  @type event ::
          {:text_delta, String.t()}
          | {:tool_use_start, index(), String.t(), String.t()}
          | {:tool_input_delta, index(), String.t()}
          | {:tool_use_stop, index(), tool_call()}
          | {:usage, Usage.t()}
          | {:message_stop, stop_reason()}
          | {:error, Error.t()}

  @type callback :: (event() -> term())
  @type outcome :: {:ok, Result.t()} | {:error, Error.t()}

  @doc """
  Runs a single turn. `:on_event` is optional and runs in the calling process.
  Its return value is ignored. Parts already delivered before an error describe
  a partial response. Execute tool calls only after a successful result.
  """
  @callback turn(Request.t(), keyword()) :: outcome()
end
