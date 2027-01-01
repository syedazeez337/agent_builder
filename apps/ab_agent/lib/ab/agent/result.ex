defmodule AB.Agent.Result do
  @moduledoc "A durable terminal result and the usage recorded for an agent run."

  @type status :: :completed | :failed | :blocked | :cancelled | :unknown
  @type t :: %__MODULE__{
          status: status(),
          reason: term(),
          report: String.t(),
          turns: non_neg_integer(),
          tokens: non_neg_integer(),
          input_tokens: non_neg_integer(),
          uncached_input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          cost_nano_usd: non_neg_integer() | nil,
          target: String.t() | nil
        }

  @enforce_keys [:status, :reason, :report, :turns, :tokens, :cost_nano_usd]
  defstruct @enforce_keys ++
              [
                :target,
                input_tokens: 0,
                uncached_input_tokens: 0,
                output_tokens: 0,
                cache_read_tokens: 0,
                cache_write_tokens: 0
              ]
end
