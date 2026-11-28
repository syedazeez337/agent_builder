defmodule AB.Journal.OperatorHold do
  @moduledoc "An ambiguous effect awaiting operator review, derived from a matching intent and outcome."

  alias AB.Journal.{EffectIntent, EffectOutcome}

  @enforce_keys [:intent, :outcome]
  defstruct [:intent, :outcome]

  @type t :: %__MODULE__{intent: EffectIntent.t(), outcome: EffectOutcome.t()}

  @doc "Validates the linked intent and checks that the outcome is ambiguous."
  @spec validate(term()) :: :ok | {:error, {:invalid_input, atom()}}
  def validate(%__MODULE__{
        intent: %EffectIntent{id: id} = intent,
        outcome: %EffectOutcome{intent_id: id, status: :ambiguous} = outcome
      }) do
    with :ok <- EffectIntent.validate(intent), do: EffectOutcome.validate(outcome)
  end

  def validate(_hold), do: {:error, {:invalid_input, :operator_hold}}
end
