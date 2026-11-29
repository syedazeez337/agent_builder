defmodule AB.Provider.Error do
  @moduledoc """
  Stable provider failure with safe diagnostic fields.

  Adapters set `:outcome` to `:not_processed` only when they can rule out
  inference. An ambiguous billable outcome is `:unknown`. A missing outcome
  carries no evidence for failover.
  """

  @type kind ::
          :rate_limited
          | :overloaded
          | :invalid_request
          | :authentication
          | :timeout_unknown_outcome
          | :transport
          | :server_error
          | :unavailable

  @enforce_keys [:type, :reason]
  defstruct [:type, :reason, :status, :retry_after_ms, :outcome, :target, attempts: []]

  @type t :: %__MODULE__{
          type: kind(),
          reason: atom(),
          status: pos_integer() | nil,
          retry_after_ms: non_neg_integer() | nil,
          outcome: :not_processed | :unknown | nil,
          target: atom() | nil,
          attempts: [{atom(), t()}]
        }
end
