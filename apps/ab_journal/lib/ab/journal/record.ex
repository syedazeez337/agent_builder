defmodule AB.Journal.Record do
  @moduledoc """
  Versioned journal envelope. The checksum is the lowercase SHA-256 hex digest
  of the canonical JSON object containing `schema_version`, `sequence`,
  `run_id`, `kind` and `payload`.

  For `"effect_intent"`, the JSON payload uses `id`, `operation` and
  `arguments`. For `"effect_outcome"`, it uses `intent_id`, `status` and
  `details`. The JSON status is the lowercase spelling of the status atom.
  """

  alias AB.Data.{Hash, ID}
  alias AB.Journal.{EffectIntent, EffectOutcome, Input}

  @enforce_keys [:sequence, :run_id, :kind, :payload, :checksum]
  defstruct [:sequence, :run_id, :kind, :payload, :checksum, schema_version: 1]

  @type payload :: map() | EffectIntent.t() | EffectOutcome.t()
  @type t :: %__MODULE__{
          sequence: pos_integer(),
          run_id: ID.t(),
          kind: String.t(),
          payload: payload(),
          checksum: Hash.digest(),
          schema_version: 1
        }
  @type validation_error :: {:invalid_input, atom()} | :unsupported_version | :checksum_mismatch

  @doc "Builds a validated version 1 envelope and computes its checksum."
  @spec new(term(), term(), term(), term()) :: {:ok, t()} | {:error, validation_error()}
  def new(run_id, sequence, kind, payload) do
    with {:ok, checksum} <- checksum(run_id, sequence, kind, payload) do
      {:ok,
       %__MODULE__{
         run_id: run_id,
         sequence: sequence,
         kind: kind,
         payload: payload,
         checksum: checksum
       }}
    end
  end

  @doc "Validates the envelope and verifies the checksum."
  @spec validate(term()) :: :ok | {:error, validation_error()}
  def validate(%__MODULE__{
        schema_version: 1,
        run_id: run_id,
        sequence: sequence,
        kind: kind,
        payload: payload,
        checksum: actual
      }) do
    with {:ok, expected} <- checksum(run_id, sequence, kind, payload) do
      if actual == expected, do: :ok, else: {:error, :checksum_mismatch}
    end
  end

  def validate(%__MODULE__{schema_version: version}) when version !== 1,
    do: {:error, :unsupported_version}

  def validate(_record), do: {:error, {:invalid_input, :record}}

  defp checksum(run_id, sequence, kind, payload) do
    cond do
      not Input.id(run_id) ->
        {:error, {:invalid_input, :run_id}}

      not Input.sequence(sequence) ->
        {:error, {:invalid_input, :sequence}}

      not Input.name(kind) ->
        {:error, {:invalid_input, :kind}}

      true ->
        with {:ok, json} <- json_payload(kind, payload) do
          case Hash.sha256_json(%{
                 "schema_version" => 1,
                 "run_id" => run_id,
                 "sequence" => sequence,
                 "kind" => kind,
                 "payload" => json
               }) do
            {:ok, _digest} = result -> result
            {:error, _reason} -> {:error, {:invalid_input, :payload}}
          end
        end
    end
  end

  defp json_payload("effect_intent", intent) do
    with :ok <- EffectIntent.validate(intent) do
      {:ok,
       %{"id" => intent.id, "operation" => intent.operation, "arguments" => intent.arguments}}
    end
  end

  defp json_payload("effect_outcome", outcome) do
    with :ok <- EffectOutcome.validate(outcome) do
      {:ok,
       %{
         "intent_id" => outcome.intent_id,
         "status" => Atom.to_string(outcome.status),
         "details" => outcome.details
       }}
    end
  end

  defp json_payload(_kind, payload) do
    if Input.payload(payload), do: {:ok, payload}, else: {:error, {:invalid_input, :payload}}
  end
end
