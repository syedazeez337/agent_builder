defmodule AB.Data.Schema.Error do
  @moduledoc """
  Structured JSON Schema validation error.

  Every error identifies where validation failed in the data (`instance_path`),
  where the constraint lives in the schema (`schema_path`), which Draft 2020-12
  keyword failed (`keyword`), a concise message, and JSON-safe `details`.
  """

  @derive JSON.Encoder
  @enforce_keys [:instance_path, :schema_path, :keyword, :message]
  defstruct [:instance_path, :schema_path, :keyword, :message, details: %{}]

  @typedoc "A single JSON Schema validation failure."
  @type t :: %__MODULE__{
          instance_path: String.t(),
          schema_path: String.t(),
          keyword: String.t(),
          message: String.t(),
          details: %{optional(String.t()) => term()}
        }

  @doc "Builds a new validation error struct."
  @spec new(String.t(), String.t(), String.t(), String.t(), map()) :: t()
  def new(instance_path, schema_path, keyword, message, details \\ %{}) do
    %__MODULE__{
      instance_path: instance_path,
      schema_path: schema_path,
      keyword: keyword,
      message: message,
      details: details
    }
  end

  @doc "Converts a validation error into a plain string-keyed JSON map."
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = error) do
    %{
      "instance_path" => error.instance_path,
      "schema_path" => error.schema_path,
      "keyword" => error.keyword,
      "message" => error.message,
      "details" => error.details
    }
  end
end
