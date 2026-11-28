defmodule AB.Journal.EffectOutcome do
  @moduledoc """
  The observed outcome of an intent. Use `:failed` for a confirmed failure
  and `:ambiguous` when the external result could not be established.
  """

  alias AB.Data.ID
  alias AB.Journal.Input

  @enforce_keys [:intent_id, :status]
  defstruct [:intent_id, :status, details: %{}]

  @type status :: :succeeded | :failed | :ambiguous
  @type t :: %__MODULE__{intent_id: ID.t(), status: status(), details: map()}

  @doc "Validates the outcome before it can enter the log."
  @spec validate(term()) ::
          :ok | {:error, {:invalid_input, :outcome | :intent_id | :status | :details}}
  def validate(%__MODULE__{intent_id: id, status: status, details: details}) do
    cond do
      not Input.id(id) -> {:error, {:invalid_input, :intent_id}}
      status not in [:succeeded, :failed, :ambiguous] -> {:error, {:invalid_input, :status}}
      not Input.payload(details) -> {:error, {:invalid_input, :details}}
      true -> :ok
    end
  end

  def validate(_outcome), do: {:error, {:invalid_input, :outcome}}
end
