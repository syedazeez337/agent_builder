defmodule AB.Provider.Error do
  @moduledoc "Stable provider failure with safe diagnostic fields."

  @type kind ::
          :rate_limited
          | :overloaded
          | :invalid_request
          | :authentication
          | :timeout_unknown_outcome
          | :transport
          | :server_error

  @enforce_keys [:type, :reason]
  defstruct [:type, :reason, :status, :retry_after_ms]

  @type t :: %__MODULE__{
          type: kind(),
          reason: atom(),
          status: pos_integer() | nil,
          retry_after_ms: non_neg_integer() | nil
        }
end
