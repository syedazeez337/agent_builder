defmodule AB.Tools.Tool do
  @moduledoc """
  Behaviour for all tools executed through `AB.Tools.dispatch/4`.

  Each tool declares its name, description, Draft 2020-12 input JSON Schema,
  optional output schema, effect class, and `call/3` entrypoint.

  Tools that read or modify files should also implement `path_fields/0` so
  `AB.Tools.Policy` can enforce path scopes before execution. Tools that return
  external content (files, shell output, web data) default to
  `untrusted_output?/0` returning `true`, which causes `AB.Tools.dispatch/4` to
  wrap their results in `AB.Tools.Untrusted`.
  """

  alias AB.Data.Schema
  alias AB.Data.Schema.Compiled
  alias AB.Tools.Context

  @effect_classes [:read, :write, :shell, :network]

  @typedoc "Side-effect classification used for policy enforcement."
  @type effect_class :: :read | :write | :shell | :network

  @typedoc "Optional JSON Schema describing the tool's output shape."
  @type output_shape :: Schema.raw_schema() | nil

  @typedoc "Monotonic deadline in milliseconds from `AB.Observe.Clock`."
  @type deadline_ms :: integer()

  @typedoc """
  Tagged return value of `call/3`.

  Return `{:ok, output}` on success, `{:error, {:unknown_effect, reason}}` when
  an external effect may have happened but its outcome could not be confirmed
  (dispatch leaves the journal intent unresolved for reconciliation), or
  `{:error, reason}` for a confirmed failure where no partial effect occurred.
  """
  @type call_result :: {:ok, term()} | {:error, {:unknown_effect, term()}} | {:error, term()}

  @doc "Unique tool name matching `^[a-z][a-z0-9_.-]{0,127}$`."
  @callback name() :: String.t()

  @doc "Short human and model-readable description of the tool."
  @callback description() :: String.t()

  @doc "JSON Schema Draft 2020-12 object describing valid tool arguments."
  @callback input_schema() :: Schema.raw_schema()

  @doc "Optional JSON Schema describing the tool output shape, or `nil`."
  @callback output_shape() :: output_shape()

  @doc "Effect class of the tool (`:read`, `:write`, `:shell`, or `:network`)."
  @callback effect_class() :: effect_class()

  @doc """
  Input argument keys that hold filesystem paths subject to policy path scopes.
  Defaults to `[]`.
  """
  @callback path_fields() :: [String.t()]

  @doc """
  Whether the tool's output contains untrusted external content that must be
  wrapped in `AB.Tools.Untrusted`. Defaults to `true`.
  """
  @callback untrusted_output?() :: boolean()

  @doc """
  Executes the tool with schema-validated `input`, role-scoped `context`, and
  a monotonic `deadline` in milliseconds.
  """
  @callback call(input :: map(), context :: Context.t(), deadline :: deadline_ms()) ::
              call_result()

  @optional_callbacks output_shape: 0, path_fields: 0, untrusted_output?: 0

  defmodule Entry do
    @moduledoc """
    Registered tool metadata paired with its compiled `ab_data` schemas.
    """

    alias AB.Data.Schema
    alias AB.Data.Schema.Compiled

    @enforce_keys [:name, :description, :module, :effect_class, :input_schema, :raw_input_schema]
    defstruct [
      :name,
      :description,
      :module,
      :effect_class,
      :input_schema,
      :raw_input_schema,
      output_schema: nil,
      raw_output_shape: nil,
      path_fields: [],
      untrusted_output?: true
    ]

    @type t :: %__MODULE__{
            name: String.t(),
            description: String.t(),
            module: module(),
            effect_class: AB.Tools.Tool.effect_class(),
            input_schema: Compiled.t(),
            raw_input_schema: Schema.raw_schema(),
            output_schema: Compiled.t() | nil,
            raw_output_shape: AB.Tools.Tool.output_shape(),
            path_fields: [String.t()],
            untrusted_output?: boolean()
          }
  end

  @doc "Returns the valid effect classes."
  @spec effect_classes() :: [effect_class()]
  def effect_classes, do: @effect_classes

  @doc "Returns `true` if `value` is a valid effect class."
  @spec valid_effect_class?(term()) :: boolean()
  def valid_effect_class?(value), do: value in @effect_classes

  @doc """
  Builds an `AB.Data.Contracts` tool definition map from a tool module.
  """
  @spec definition(module()) :: {:ok, map()} | {:error, term()}
  def definition(module) when is_atom(module) do
    with :ok <- ensure_callbacks(module),
         {:ok, effect_class} <- fetch_effect_class(module),
         {:ok, path_fields} <- fetch_path_fields(module),
         {:ok, untrusted?} <- fetch_untrusted(module) do
      raw_output = fetch_output_shape(module)

      base = %{
        "name" => module.name(),
        "description" => module.description(),
        "input_schema" => module.input_schema(),
        "read_only" => effect_class == :read,
        "metadata" => %{
          "effect_class" => Atom.to_string(effect_class),
          "path_fields" => path_fields,
          "untrusted_output" => untrusted?
        }
      }

      def_map =
        if is_nil(raw_output) do
          base
        else
          Map.put(base, "output_schema", raw_output)
        end

      {:ok, def_map}
    end
  end

  def definition(_other), do: {:error, {:invalid_tool, :expected_module}}

  @doc """
  Returns the declared `path_fields/0` for `module`, or `[]` if not implemented.
  """
  @spec path_fields(module()) :: [String.t()]
  def path_fields(module) when is_atom(module) do
    if function_exported?(module, :path_fields, 0), do: module.path_fields(), else: []
  end

  @doc """
  Returns whether `module` produces untrusted output (defaults to `true`).
  """
  @spec untrusted_output?(module()) :: boolean()
  def untrusted_output?(module) when is_atom(module) do
    if function_exported?(module, :untrusted_output?, 0),
      do: module.untrusted_output?(),
      else: true
  end

  @doc """
  Returns the declared `output_shape/0` for `module`, or `nil` if not implemented.
  """
  @spec output_shape(module()) :: output_shape()
  def output_shape(module) when is_atom(module) do
    fetch_output_shape(module)
  end

  defp ensure_callbacks(module) do
    required = [name: 0, description: 0, input_schema: 0, effect_class: 0, call: 3]

    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        missing =
          Enum.reject(required, fn {fun, arity} -> function_exported?(module, fun, arity) end)

        if missing == [] do
          :ok
        else
          {:error, {:invalid_tool, {:missing_callbacks, missing}}}
        end

      {:error, _reason} ->
        {:error, {:invalid_tool, {:module_not_loaded, module}}}
    end
  end

  defp fetch_effect_class(module) do
    effect_class = module.effect_class()

    if valid_effect_class?(effect_class) do
      {:ok, effect_class}
    else
      {:error, {:invalid_tool, {:invalid_effect_class, effect_class}}}
    end
  end

  defp fetch_path_fields(module) do
    fields = path_fields(module)

    if is_list(fields) and Enum.all?(fields, &(is_binary(&1) and byte_size(&1) > 0)) do
      {:ok, fields}
    else
      {:error, {:invalid_tool, :invalid_path_fields}}
    end
  end

  defp fetch_untrusted(module) do
    flag = untrusted_output?(module)

    if is_boolean(flag) do
      {:ok, flag}
    else
      {:error, {:invalid_tool, :invalid_untrusted_flag}}
    end
  end

  defp fetch_output_shape(module) do
    if function_exported?(module, :output_shape, 0), do: module.output_shape(), else: nil
  end
end
