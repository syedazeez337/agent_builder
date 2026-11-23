defmodule AB.Data.Contracts do
  @moduledoc """
  Built-in JSON Schema Draft 2020-12 contracts for agent_builder boundaries.

  Covers the core boundary payloads defined in rung 3:

    * Tool definitions, tool calls, and tool arguments (`:tool_definition`,
      `:tool_call`, `compile_tool_definition/1`, and `validate_tool_arguments/2`)
    * Durable worker reports (`:report`)
    * Worker-engine plugin results (`:plugin_result`)

  Built-in contracts are compiled once at application startup, before any
  caller runs, and kept in `:persistent_term`. Compiled regex handles stay out
  of BEAM compile-time literals, and concurrent callers never compile twice.
  Both JSON strings and Elixir map inputs pass through the strict JSON data
  boundary before schema validation.

  Emits `:telemetry` event `[:ab, :data, :contract, :validate]`.
  """

  alias AB.Data.JSON
  alias AB.Data.Schema
  alias AB.Data.Schema.Compiled
  alias AB.Data.Schema.Error
  alias AB.Data.Telemetry

  @dialect "https://json-schema.org/draft/2020-12/schema"
  @statuses ["completed", "failed", "blocked", "cancelled", "unknown"]
  @contract_names [:tool_definition, :tool_call, :report, :plugin_result]

  @typedoc "Named built-in contract identifier."
  @type contract_name :: :tool_definition | :tool_call | :report | :plugin_result

  @typedoc "Validated tool definition paired with its compiled input and output schemas."
  @type compiled_tool :: %{
          definition: map(),
          input_schema: Compiled.t(),
          output_schema: Compiled.t() | nil
        }

  @typedoc "Error returned when validating a contract payload."
  @type validation_error ::
          JSON.decode_error()
          | Schema.compile_error()
          | Schema.isolated_error()
          | [Error.t()]
          | {:invalid_input, :expected_object_or_json | JSON.value_error()}
          | {:invalid_tool_schema, String.t(), Schema.compile_error() | Schema.isolated_error()}

  # Called only from AB.Data.Application.start/2, which the application
  # controller serializes, so each built-in contract compiles exactly once
  # before any caller can use it.
  @doc false
  @spec init_cache() :: :ok
  def init_cache do
    for name <- @contract_names, :persistent_term.get(cache_key(name), nil) == nil do
      {:ok, raw} = schema(name)
      :persistent_term.put(cache_key(name), Schema.compile!(raw))
    end

    :ok
  end

  @doc "Returns the raw Draft 2020-12 schema for a built-in contract."
  @spec schema(contract_name()) :: {:ok, Schema.raw_schema()} | {:error, :unknown_contract}
  def schema(:tool_definition), do: {:ok, tool_definition_schema()}
  def schema(:tool_call), do: {:ok, tool_call_schema()}
  def schema(:report), do: {:ok, report_schema()}
  def schema(:plugin_result), do: {:ok, plugin_result_schema()}
  def schema(_other), do: {:error, :unknown_contract}

  @doc "Returns a cached compiled Draft 2020-12 schema for a built-in contract."
  @spec compiled(contract_name()) :: {:ok, Compiled.t()} | {:error, :unknown_contract}
  # Raises ArgumentError when :ab_data is not started: a programmer error.
  def compiled(name) when name in @contract_names do
    {:ok, :persistent_term.get(cache_key(name))}
  end

  def compiled(_other), do: {:error, :unknown_contract}

  defp cache_key(name), do: {__MODULE__, :compiled, name}

  @doc "Returns the Draft 2020-12 schema for a tool definition."
  @spec tool_definition_schema() :: Schema.raw_schema()
  def tool_definition_schema do
    %{
      "$schema" => @dialect,
      "type" => "object",
      "required" => ["name", "description", "input_schema"],
      "additionalProperties" => false,
      "properties" => %{
        "name" => %{
          "type" => "string",
          "pattern" => "^[a-z][a-z0-9_.-]{0,127}$"
        },
        "description" => %{"type" => "string", "minLength" => 1},
        "input_schema" => %{"type" => "object"},
        "output_schema" => %{"type" => ["object", "null"]},
        "version" => %{"type" => "string", "minLength" => 1},
        "read_only" => %{"type" => "boolean"},
        "metadata" => %{"type" => "object"}
      }
    }
  end

  @doc "Returns the Draft 2020-12 schema for a tool call envelope."
  @spec tool_call_schema() :: Schema.raw_schema()
  def tool_call_schema do
    %{
      "$schema" => @dialect,
      "type" => "object",
      "required" => ["id", "tool", "arguments"],
      "additionalProperties" => false,
      "properties" => %{
        "id" => %{"type" => "string", "minLength" => 1},
        "tool" => %{
          "type" => "string",
          "pattern" => "^[a-z][a-z0-9_.-]{0,127}$"
        },
        "arguments" => %{"type" => "object"},
        "actor_id" => %{"type" => ["string", "null"]},
        "intent_id" => %{"type" => ["string", "null"]},
        "run_id" => %{"type" => ["string", "null"]}
      }
    }
  end

  @doc "Returns the Draft 2020-12 schema for a durable worker report."
  @spec report_schema() :: Schema.raw_schema()
  def report_schema do
    report_body()
    |> Map.put("$schema", @dialect)
    |> Map.put("$defs", shared_defs())
  end

  @doc "Returns the Draft 2020-12 schema for a worker-engine plugin result."
  @spec plugin_result_schema() :: Schema.raw_schema()
  def plugin_result_schema do
    defs =
      shared_defs()
      |> Map.put("usage", usage_def())
      |> Map.put("report", report_body())

    %{
      "$schema" => @dialect,
      "$defs" => defs,
      "type" => "object",
      "required" => ["schema_version", "plugin", "status"],
      "additionalProperties" => false,
      "properties" => %{
        "schema_version" => %{"const" => 1},
        "plugin" => %{"type" => "string", "minLength" => 1},
        "plugin_version" => %{"type" => ["string", "null"]},
        "status" => %{"type" => "string", "enum" => @statuses},
        "session_id" => %{"type" => ["string", "null"]},
        "exit_code" => %{"type" => ["integer", "null"]},
        "report" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"$ref" => "#/$defs/report"}
          ]
        },
        "usage" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"$ref" => "#/$defs/usage"}
          ]
        },
        "error" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"$ref" => "#/$defs/error"}
          ]
        },
        "events_blob" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"$ref" => "#/$defs/digest"}
          ]
        },
        "metadata" => %{"type" => "object"}
      },
      "allOf" => [
        %{
          "if" => %{
            "required" => ["status"],
            "properties" => %{"status" => %{"const" => "completed"}}
          },
          "then" => %{
            "required" => ["report"],
            "properties" => %{"report" => %{"type" => "object"}}
          }
        },
        %{
          "if" => %{
            "required" => ["status"],
            "properties" => %{"status" => %{"const" => "failed"}}
          },
          "then" => %{
            "required" => ["error"],
            "properties" => %{"error" => %{"type" => "object"}}
          }
        }
      ]
    }
  end

  @doc """
  Validates a tool definition (map or JSON string) and returns the definition
  paired with its compiled `input_schema` and optional `output_schema` handles so
  callers can reuse them on every tool invocation without recompiling.

  Embedded tool schemas are compiled through `AB.Data.Schema.compile_isolated/2`
  so untrusted tool definitions run inside the bounded, supervised worker pool.
  """
  @spec compile_tool_definition(
          map() | String.t(),
          [Schema.compile_option() | Schema.isolated_option()]
        ) :: {:ok, compiled_tool()} | {:error, validation_error()}
  def compile_tool_definition(input, opts \\ []) when is_list(opts) do
    start = System.monotonic_time()

    result =
      with {:ok, payload} <- coerce_object(input),
           {:ok, compiled_contract} <- compiled(:tool_definition),
           :ok <- Schema.validate(compiled_contract, payload),
           {:ok, input_schema} <- compile_embedded_schema(payload, "input_schema", opts),
           {:ok, output_schema} <- compile_embedded_schema(payload, "output_schema", opts) do
        {:ok,
         %{
           definition: payload,
           input_schema: input_schema,
           output_schema: output_schema
         }}
      end

    emit_contract_telemetry(:tool_definition, start, result)
    result
  end

  @doc "Validates a tool call envelope (map or JSON string)."
  @spec validate_tool_call(map() | String.t()) :: {:ok, map()} | {:error, validation_error()}
  def validate_tool_call(input) do
    validate_contract(:tool_call, input)
  end

  @doc """
  Validates tool call arguments (map or JSON string) against the compiled
  `input_schema` handle that `compile_tool_definition/1` returned at
  registration, so no call compiles a schema.

  Runs through `AB.Data.Schema.validate_isolated/3` so untrusted tool schemas
  and arguments cannot exhaust the caller's time or heap.
  """
  @spec validate_tool_arguments(
          Compiled.t(),
          map() | String.t(),
          [Schema.validate_option() | Schema.isolated_option()]
        ) :: {:ok, map()} | {:error, validation_error()}
  def validate_tool_arguments(%Compiled{} = compiled_schema, args, opts \\ [])
      when is_list(opts) do
    start = System.monotonic_time()

    result =
      with {:ok, payload} <- coerce_object(args, Keyword.take(opts, [:max_depth, :max_nodes])),
           :ok <- Schema.validate_isolated(compiled_schema, payload, opts) do
        {:ok, payload}
      end

    emit_contract_telemetry(:tool_arguments, start, result)
    result
  end

  @doc "Validates a worker report payload (map or JSON string)."
  @spec validate_report(map() | String.t()) :: {:ok, map()} | {:error, validation_error()}
  def validate_report(input) do
    validate_contract(:report, input)
  end

  @doc "Validates a worker-engine plugin result payload (map or JSON string)."
  @spec validate_plugin_result(map() | String.t()) ::
          {:ok, map()} | {:error, validation_error()}
  def validate_plugin_result(input) do
    validate_contract(:plugin_result, input)
  end

  defp validate_contract(name, input) do
    start = System.monotonic_time()

    result =
      with {:ok, payload} <- coerce_object(input),
           {:ok, compiled_contract} <- compiled(name),
           :ok <- Schema.validate(compiled_contract, payload) do
        {:ok, payload}
      end

    emit_contract_telemetry(name, start, result)
    result
  end

  defp emit_contract_telemetry(contract, start, result) do
    {status, reason_tag} =
      case result do
        {:ok, _payload} -> {:ok, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :contract, :validate],
      %{duration: Telemetry.duration_since(start)},
      %{contract: contract, result: status, reason: reason_tag}
    )
  end

  defp coerce_object(input, opts \\ [])

  defp coerce_object(binary, opts) when is_binary(binary) do
    with {:ok, map} <- JSON.decode_object(binary, [reject_duplicate_keys: true] ++ opts),
         :ok <- validate_json_object(map, opts) do
      {:ok, map}
    end
  end

  defp coerce_object(map, opts) when is_map(map) and not is_struct(map) do
    with :ok <- validate_json_object(map, opts) do
      {:ok, map}
    end
  end

  defp coerce_object(_other, _opts) do
    {:error, {:invalid_input, :expected_object_or_json}}
  end

  defp validate_json_object(map, opts) do
    case JSON.validate_value(map, opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_input, reason}}
    end
  end

  defp compile_embedded_schema(payload, key, opts) do
    case Map.fetch(payload, key) do
      {:ok, nil} ->
        {:ok, nil}

      :error ->
        {:ok, nil}

      {:ok, raw} ->
        case Schema.compile_isolated(raw, opts) do
          {:ok, compiled_handle} -> {:ok, compiled_handle}
          {:error, reason} -> {:error, {:invalid_tool_schema, key, reason}}
        end
    end
  end

  defp report_body do
    %{
      "type" => "object",
      "required" => ["schema_version", "id", "status", "summary", "created_at"],
      "additionalProperties" => false,
      "properties" => %{
        "schema_version" => %{"const" => 1},
        "id" => %{"type" => "string", "minLength" => 1},
        "status" => %{"type" => "string", "enum" => @statuses},
        "summary" => %{"type" => "string", "minLength" => 1},
        "created_at" => %{"type" => "string", "format" => "date-time"},
        "issue_id" => %{"type" => ["string", "null"]},
        "run_id" => %{"type" => ["string", "null"]},
        "head_sha" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"type" => "string", "pattern" => "^[0-9a-f]{40}$"}
          ]
        },
        "artifacts" => %{
          "type" => "array",
          "items" => %{"$ref" => "#/$defs/artifact"}
        },
        "checks" => %{
          "type" => "array",
          "items" => %{"$ref" => "#/$defs/check"}
        },
        "findings" => %{
          "type" => "array",
          "items" => %{"$ref" => "#/$defs/finding"}
        },
        "error" => %{
          "oneOf" => [
            %{"type" => "null"},
            %{"$ref" => "#/$defs/error"}
          ]
        },
        "metadata" => %{"type" => "object"}
      }
    }
  end

  defp shared_defs do
    %{
      "digest" => %{
        "type" => "string",
        "pattern" => "^(sha256:)?[0-9a-f]{64}$"
      },
      "error" => %{
        "type" => "object",
        "required" => ["code", "message"],
        "additionalProperties" => false,
        "properties" => %{
          "code" => %{"type" => "string", "minLength" => 1},
          "message" => %{"type" => "string", "minLength" => 1},
          "retryable" => %{"type" => "boolean"},
          "details" => %{"type" => "object"}
        }
      },
      "artifact" => %{
        "type" => "object",
        "required" => ["name", "digest", "size"],
        "additionalProperties" => false,
        "properties" => %{
          "name" => %{"type" => "string", "minLength" => 1},
          "digest" => %{"$ref" => "#/$defs/digest"},
          "size" => %{"type" => "integer", "minimum" => 0},
          "media_type" => %{"type" => "string", "minLength" => 1}
        }
      },
      "check" => %{
        "type" => "object",
        "required" => ["command", "exit_code", "passed"],
        "additionalProperties" => false,
        "properties" => %{
          "command" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{"type" => "string"}
          },
          "exit_code" => %{"type" => "integer"},
          "passed" => %{"type" => "boolean"},
          "output_blob" => %{
            "oneOf" => [
              %{"type" => "null"},
              %{"$ref" => "#/$defs/digest"}
            ]
          }
        }
      },
      "finding" => %{
        "type" => "object",
        "required" => ["severity", "message"],
        "additionalProperties" => false,
        "properties" => %{
          "severity" => %{"type" => "string", "enum" => ["info", "warning", "error"]},
          "message" => %{"type" => "string", "minLength" => 1},
          "must_fix" => %{"type" => "boolean"},
          "path" => %{"type" => ["string", "null"]},
          "line" => %{"type" => ["integer", "null"], "minimum" => 1}
        }
      }
    }
  end

  defp usage_def do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "input_tokens" => %{"type" => "integer", "minimum" => 0},
        "output_tokens" => %{"type" => "integer", "minimum" => 0},
        "cache_read_tokens" => %{"type" => "integer", "minimum" => 0},
        "cache_write_tokens" => %{"type" => "integer", "minimum" => 0},
        "duration_ms" => %{"type" => "integer", "minimum" => 0}
      }
    }
  end
end
