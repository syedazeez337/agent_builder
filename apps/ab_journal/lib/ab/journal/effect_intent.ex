defmodule AB.Journal.EffectIntent do
  @moduledoc "A stable effect ID, operation name and redacted arguments for reconciliation."

  alias AB.Data.ID
  alias AB.Journal.Input

  @enforce_keys [:id, :operation, :arguments]
  defstruct [:id, :operation, :arguments]

  @type t :: %__MODULE__{id: ID.t(), operation: String.t(), arguments: map()}

  @doc "Validates the intent before it can enter the log."
  @spec validate(term()) ::
          :ok | {:error, {:invalid_input, :intent | :intent_id | :operation | :arguments}}
  def validate(%__MODULE__{id: id, operation: operation, arguments: arguments}) do
    cond do
      not Input.id(id) -> {:error, {:invalid_input, :intent_id}}
      not Input.name(operation) -> {:error, {:invalid_input, :operation}}
      not Input.payload(arguments) -> {:error, {:invalid_input, :arguments}}
      true -> :ok
    end
  end

  def validate(_intent), do: {:error, {:invalid_input, :intent}}
end
