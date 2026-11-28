defmodule AB.Journal.Run do
  @moduledoc "Versioned identity and creation time for a run log."

  alias AB.Data.ID
  alias AB.Journal.Input

  @enforce_keys [:id, :created_at_ms]
  defstruct [:id, :created_at_ms, schema_version: 1]

  @type t :: %__MODULE__{
          id: ID.t(),
          created_at_ms: non_neg_integer(),
          schema_version: 1
        }

  @doc "Validates the run ID, Unix timestamp in milliseconds, and schema version."
  @spec validate(term()) ::
          :ok | {:error, {:invalid_input, :run | :run_id | :created_at_ms} | :unsupported_version}
  def validate(%__MODULE__{schema_version: 1, id: id, created_at_ms: timestamp}) do
    cond do
      not Input.id(id) ->
        {:error, {:invalid_input, :run_id}}

      not (is_integer(timestamp) and timestamp in 0..253_402_300_799_999) ->
        {:error, {:invalid_input, :created_at_ms}}

      true ->
        :ok
    end
  end

  def validate(%__MODULE__{schema_version: version}) when version !== 1,
    do: {:error, :unsupported_version}

  def validate(_run), do: {:error, {:invalid_input, :run}}
end
