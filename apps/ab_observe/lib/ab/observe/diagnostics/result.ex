defmodule AB.Observe.Diagnostics.Result do
  @moduledoc """
  The result of one diagnostic check.

  The duration is measured inside the check task. A timeout reports the
  configured timeout. Zero is used if the task is killed without a result.
  A crash or timeout gives the result error status and a string under the
  "reason" key in details.
  """

  @enforce_keys [:check, :name, :status, :summary, :details, :duration_ms]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          check: module(),
          name: String.t(),
          status: AB.Observe.Diagnostics.Check.status(),
          summary: String.t(),
          details: map(),
          duration_ms: non_neg_integer()
        }
end
