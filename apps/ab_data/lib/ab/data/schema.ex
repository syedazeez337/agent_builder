defmodule AB.Data.Schema do
  @moduledoc """
  JSON Schema Draft 2020-12 compilation and validation backed by `JSV`.

  `ab_data` standardizes on JSON Schema Draft 2020-12
  (`"https://json-schema.org/draft/2020-12/schema"`), matching MCP, OpenAPI 3.1,
  and model tool-calling contracts.

  ## Data-only security boundary

  Schemas are strictly data-only and resolved offline:

    * Every schema document (root, nested resources, and `:registry` entries) is
      validated against the strict JSON data model and the embedded Draft 2020-12
      meta-schema before compilation.
    * JSV's `jsv-cast` and `x-jsv-cast` cast specs are rejected anywhere in any
      document, not only at schema keywords, because a JSON pointer `$ref` can
      make JSV build any location as a schema. Custom `$vocabulary`
      declarations and `jsv:` URIs are rejected before compilation, and the
      resolver chain aborts on misses so `JSV.Resolver.Internal` and remote
      network fetchers are never reachable.
    * Every `$defs` and `definitions` entry, at any depth, is compiled even
      when unused, so a broken reference fails at compile time. Definitions
      inside an embedded resource whose `$id` cannot be resolved to an absolute
      URI are compiled only when referenced. Reference targets inside extension
      objects are checked against the policy and Draft 2020-12 meta-schema at
      compile time.
    * Exact integer and decimal arithmetic is used for `multipleOf`,
      mathematical numeric equality is used for `uniqueItems`, and ECMA-262 `$`
      anchors reject trailing newlines.
    * Validation inputs are checked recursively against the JSON data model
      (rejecting PIDs, references, functions, tuples, structs, atom keys, and
      invalid UTF-8) before JSV evaluation.

  ## Bounded and isolated execution

  `compile/2` and `validate/3` enforce structural limits (`:max_schema_bytes`,
  `:max_schema_depth`, `:max_schema_nodes`, `:max_refs`, `:max_ref_depth`,
  `:max_depth`, `:max_nodes`, and `:max_errors`). Reference depth uses a
  conservative upper bound for groups of mutually recursive schemas.
  For untrusted schemas or
  untrusted large payloads, use `compile_isolated/2` and `validate_isolated/3`,
  which run through `AB.Data.Schema.Isolator` and `AB.Data.TaskSupervisor` with
  bounded concurrency, an end-to-end monotonic `:timeout` covering admission
  and execution, automatic worker termination if the caller dies, and a
  `max_heap_size` crash boundary.

  ## Missing versus null

  In Draft 2020-12, `"required": ["field"]` checks key presence only:

    * `{}` fails `required`.
    * `%{"field" => nil}` satisfies `required`, and is then checked against the
      property's `"type"` (failing `"string"`, passing `["string", "null"]`).

  Emits `:telemetry` events `[:ab, :data, :schema, :compile]`,
  `[:ab, :data, :schema, :validate]`, and `[:ab, :data, :schema, :isolated]`.
  """

  alias AB.Data.JSON
  alias AB.Data.Schema.ApplicatorVocabulary
  alias AB.Data.Schema.Compiled
  alias AB.Data.Schema.Error
  alias AB.Data.Schema.Isolator
  alias AB.Data.Schema.Policy
  alias AB.Data.Schema.RegistryResolver
  alias AB.Data.Schema.ValidationVocabulary
  alias AB.Data.Telemetry

  @dialect_https "https://json-schema.org/draft/2020-12/schema"
  @meta_schema_key {__MODULE__, :draft202012_meta_schema}
  @default_max_errors 100
  @default_isolated_timeout_ms 5_000
  @default_max_heap_words 4_000_000
  @max_diagnostic_bytes 256

  @typedoc "Raw JSON Schema document (boolean or string-keyed map)."
  @type raw_schema :: Compiled.raw_schema()

  @typedoc "Options for `compile/2` and `compile!/2`."
  @type compile_option ::
          {:formats, boolean() | [module()]}
          | {:registry, %{String.t() => raw_schema()}}
          | {:max_schema_depth, pos_integer()}
          | {:max_schema_nodes, pos_integer()}
          | {:max_schema_bytes, pos_integer()}
          | {:max_refs, pos_integer()}
          | {:max_ref_depth, pos_integer()}

  @typedoc "Options for `validate/3` and `valid?/3`."
  @type validate_option ::
          {:formats, boolean() | [module()]}
          | {:max_depth, pos_integer()}
          | {:max_nodes, pos_integer()}
          | {:max_errors, pos_integer()}

  @typedoc "Options for `compile_isolated/2` and `validate_isolated/3`."
  @type isolated_option ::
          {:timeout, pos_integer()}
          | {:max_heap_words, pos_integer()}
          | {:isolator, GenServer.server()}

  @typedoc "Execution errors specific to `compile_isolated/2` and `validate_isolated/3`."
  @type isolated_error ::
          :timeout
          | :heap_limit_exceeded
          | :overloaded
          | {:task_crashed, term()}

  @typedoc "Errors returned when a schema fails to compile."
  @type compile_error ::
          {:unsupported_dialect, String.t()}
          | {:disallowed_keyword, String.t()}
          | {:disallowed_uri, String.t()}
          | {:schema_too_large, non_neg_integer(), pos_integer()}
          | {:schema_too_deep, pos_integer()}
          | {:schema_too_complex, pos_integer()}
          | {:max_refs_exceeded, pos_integer()}
          | {:max_ref_depth_exceeded, pos_integer()}
          | {:invalid_schema, String.t()}
          | {:invalid_option, atom()}

  @typedoc "Result of compiling a schema."
  @type compile_result :: {:ok, Compiled.t()} | {:error, compile_error()}

  @typedoc "Result of validating an instance."
  @type validate_result :: :ok | {:error, [Error.t()]}

  @callback compile(raw_schema(), [compile_option()]) :: compile_result()
  @callback validate(Compiled.t(), term(), [validate_option()]) :: validate_result()

  @doc "Returns the supported JSON Schema dialect URI (Draft 2020-12)."
  @spec dialect() :: String.t()
  def dialect, do: @dialect_https

  # Called only from AB.Data.Application.start/2, which the application
  # controller serializes, so the meta-schema is built exactly once before any
  # caller can compile a schema.
  @doc false
  @spec init_meta_schema() :: :ok
  def init_meta_schema do
    if :persistent_term.get(@meta_schema_key, nil) == nil do
      meta_raw = JSV.Resolver.Embedded.Draft202012.Schema.json_schema()

      built =
        JSV.build!(meta_raw,
          default_meta: @dialect_https,
          formats: false,
          atoms: false,
          warnings: :silence,
          resolver: {RegistryResolver, schemas: %{}},
          vocabularies: custom_vocabularies()
        )

      :persistent_term.put(@meta_schema_key, built)
    end

    :ok
  end

  @doc """
  Compiles a JSON Schema Draft 2020-12 document using `JSV`.

  Validates input shape, JSON data-only policy, structural bounds, Draft 2020-12
  meta-schema conformance, `$schema` dialects across nested resources, and
  references (including unused `$defs` entries) up front so broken schemas fail
  at registration time.
  """
  @spec compile(term(), [compile_option()]) :: compile_result()
  def compile(raw_schema, opts \\ []) when is_list(opts) do
    start = System.monotonic_time()
    formats = Keyword.get(opts, :formats, true)
    registry = Keyword.get(opts, :registry, %{})

    result =
      with :ok <- validate_formats_opt(formats),
           :ok <- validate_registry_opt(registry),
           {:ok, limits} <- Policy.parse_limits(opts),
           {:ok, prepared} <- Policy.prepare(raw_schema, registry, limits),
           :ok <- validate_against_meta_schema(prepared),
           {:ok, root} <- build_jsv(prepared, formats) do
        {:ok, %Compiled{dialect: @dialect_https, root: root, formats: formats}}
      end

    {status, reason_tag} =
      case result do
        {:ok, _compiled} -> {:ok, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :schema, :compile],
      %{duration: Telemetry.duration_since(start)},
      %{result: status, dialect: @dialect_https, formats: formats != false, reason: reason_tag}
    )

    result
  end

  @doc "Compiles a JSON Schema Draft 2020-12 document or raises `ArgumentError`."
  @spec compile!(term(), [compile_option()]) :: Compiled.t()
  def compile!(raw_schema, opts \\ []) when is_list(opts) do
    case compile(raw_schema, opts) do
      {:ok, compiled} -> compiled
      {:error, reason} -> raise ArgumentError, "invalid JSON Schema: #{inspect(reason)}"
    end
  end

  @doc """
  Compiles an untrusted schema inside a bounded, supervised worker under
  `AB.Data.Schema.Isolator` and `AB.Data.TaskSupervisor` with an explicit
  end-to-end `:timeout` (default 5000 ms) and `:max_heap_words` crash boundary
  (default 4_000_000 words).
  """
  @spec compile_isolated(term(), [compile_option() | isolated_option()]) ::
          compile_result() | {:error, isolated_error()}
  def compile_isolated(raw_schema, opts \\ []) when is_list(opts) do
    run_isolated(:compile, opts, fn compile_opts ->
      compile(raw_schema, compile_opts)
    end)
  end

  @doc """
  Validates `instance` against a pre-compiled schema.

  Format policy is bound at `compile/2` time; passing a different `:formats`
  option returns a schema error instead of recompiling.
  """
  @spec validate(Compiled.t(), term(), [validate_option()]) :: validate_result()
  def validate(%Compiled{} = compiled, instance, opts \\ []) when is_list(opts) do
    start = System.monotonic_time()
    result = do_validate(compiled, instance, opts)

    {status, error_count, reason_tag} =
      case result do
        :ok -> {:ok, 0, nil}
        {:error, errors} -> {:error, length(errors), :validation_failed}
      end

    Telemetry.emit(
      [:ab, :data, :schema, :validate],
      %{duration: Telemetry.duration_since(start), error_count: error_count},
      %{result: status, reason: reason_tag}
    )

    result
  end

  @doc """
  Validates `instance` inside a bounded, supervised worker under
  `AB.Data.Schema.Isolator` and `AB.Data.TaskSupervisor` with an explicit
  end-to-end `:timeout` (default 5000 ms) and `:max_heap_words` crash boundary
  (default 4_000_000 words).
  """
  @spec validate_isolated(Compiled.t(), term(), [validate_option() | isolated_option()]) ::
          validate_result() | {:error, isolated_error()}
  def validate_isolated(%Compiled{} = compiled, instance, opts \\ []) when is_list(opts) do
    run_isolated(:validate, opts, fn val_opts ->
      validate(compiled, instance, val_opts)
    end)
  end

  @doc "Returns `true` if `instance` is valid against a pre-compiled schema."
  @spec valid?(Compiled.t(), term(), [validate_option()]) :: boolean()
  def valid?(%Compiled{} = compiled, instance, opts \\ []) when is_list(opts) do
    validate(compiled, instance, opts) == :ok
  end

  @doc "Converts a list of validation errors into plain JSON-serializable maps."
  @spec format_errors([Error.t()]) :: [%{String.t() => term()}]
  def format_errors(errors) when is_list(errors) do
    Enum.map(errors, &Error.to_map/1)
  end

  # --- Isolation Boundary ---

  defp run_isolated(operation, opts, fun) do
    start = System.monotonic_time()
    timeout = Keyword.get(opts, :timeout, @default_isolated_timeout_ms)
    max_heap_words = Keyword.get(opts, :max_heap_words, @default_max_heap_words)
    isolator = Keyword.get(opts, :isolator, Isolator)
    inner_opts = Keyword.drop(opts, [:timeout, :max_heap_words, :isolator])

    result =
      cond do
        not is_integer(timeout) or timeout < 1 ->
          {:error, {:invalid_option, :timeout}}

        not is_integer(max_heap_words) or max_heap_words < 1 ->
          {:error, {:invalid_option, :max_heap_words}}

        true ->
          Isolator.run(isolator, operation, timeout, max_heap_words, fn -> fun.(inner_opts) end)
      end

    {status, reason_tag} =
      case result do
        :ok -> {:ok, nil}
        {:ok, _val} -> {:ok, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :schema, :isolated],
      %{duration: Telemetry.duration_since(start)},
      %{operation: operation, result: status, reason: reason_tag}
    )

    result
  end

  # --- Validation Helpers ---

  defp do_validate(%Compiled{} = compiled, instance, opts) do
    with :ok <- check_formats_binding(compiled, opts),
         {:ok, max_depth, max_nodes, max_errors} <- parse_validate_limits(opts),
         :ok <- check_instance_boundary(instance, max_depth, max_nodes) do
      case JSV.validate(instance, compiled.root, cast: false, cast_formats: false) do
        {:ok, _validated} ->
          :ok

        {:error, validation_error} ->
          {:error, map_validation_error(validation_error, max_errors)}
      end
    end
  end

  defp check_formats_binding(%Compiled{formats: bound}, opts) do
    case Keyword.fetch(opts, :formats) do
      :error ->
        :ok

      {:ok, ^bound} ->
        :ok

      {:ok, _other} ->
        msg = "format policy is bound at compile/2 time; compile a handle with :formats"
        {:error, [Error.new("", "", "schema", msg)]}
    end
  end

  defp parse_validate_limits(opts) do
    max_depth = Keyword.get(opts, :max_depth, JSON.default_max_depth())
    max_nodes = Keyword.get(opts, :max_nodes, JSON.default_max_nodes())
    max_errors = Keyword.get(opts, :max_errors, @default_max_errors)

    cond do
      not is_integer(max_depth) or max_depth < 1 ->
        {:error, [Error.new("", "", "schema", "invalid validation option: :max_depth")]}

      not is_integer(max_nodes) or max_nodes < 1 ->
        {:error, [Error.new("", "", "schema", "invalid validation option: :max_nodes")]}

      not is_integer(max_errors) or max_errors < 1 ->
        {:error, [Error.new("", "", "schema", "invalid validation option: :max_errors")]}

      true ->
        {:ok, max_depth, max_nodes, max_errors}
    end
  end

  defp check_instance_boundary(instance, max_depth, max_nodes) do
    case JSON.validate_value(instance, max_depth: max_depth, max_nodes: max_nodes) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, [json_value_error(reason)]}
    end
  end

  defp json_value_error({:invalid_utf8, path}) do
    Error.new(
      path,
      "",
      "json",
      "value contains invalid UTF-8 bytes",
      %{"reason" => "invalid_utf8"}
    )
  end

  defp json_value_error({:invalid_key, path}) do
    Error.new(
      path,
      "",
      "json",
      "object keys must be UTF-8 strings",
      %{"reason" => "invalid_key"}
    )
  end

  defp json_value_error({:unsupported_type, path, type_tag}) do
    Error.new(
      path,
      "",
      "json",
      "value is not a JSON type (#{type_tag})",
      %{"reason" => "unsupported_type", "type" => Atom.to_string(type_tag)}
    )
  end

  defp json_value_error({:improper_list, path}) do
    Error.new(
      path,
      "",
      "json",
      "list must be a proper JSON array",
      %{"reason" => "improper_list"}
    )
  end

  defp json_value_error({:max_depth_exceeded, path, limit}) do
    Error.new(
      path,
      "",
      "json",
      "value exceeds maximum nesting depth of #{limit}",
      %{"reason" => "max_depth_exceeded", "limit" => limit}
    )
  end

  defp json_value_error({:max_nodes_exceeded, limit}) do
    Error.new(
      "",
      "",
      "json",
      "value exceeds maximum node count of #{limit}",
      %{"reason" => "max_nodes_exceeded", "limit" => limit}
    )
  end

  # --- Compilation Helpers ---

  defp validate_formats_opt(formats) when is_boolean(formats), do: :ok

  defp validate_formats_opt(formats) when is_list(formats) do
    if Enum.all?(formats, &is_atom/1), do: :ok, else: {:error, {:invalid_option, :formats}}
  end

  defp validate_formats_opt(_other), do: {:error, {:invalid_option, :formats}}

  defp validate_registry_opt(registry) when is_map(registry) and not is_struct(registry) do
    if Enum.all?(registry, fn {uri, _schema} -> is_binary(uri) and byte_size(uri) > 0 end) do
      :ok
    else
      {:error, {:invalid_option, :registry}}
    end
  end

  defp validate_registry_opt(_other), do: {:error, {:invalid_option, :registry}}

  defp validate_against_meta_schema(prepared) do
    # Raises ArgumentError when :ab_data is not started: a programmer error.
    meta_root = :persistent_term.get(@meta_schema_key)

    with :ok <- check_meta_doc(meta_root, prepared.root, "root"),
         :ok <- check_meta_docs(meta_root, prepared.registry) do
      check_meta_docs(meta_root, prepared.extra_meta_docs)
    end
  end

  defp check_meta_docs(meta_root, pairs) do
    Enum.reduce_while(pairs, :ok, fn {label, doc}, :ok ->
      case check_meta_doc(meta_root, doc, label) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp check_meta_doc(meta_root, doc, label) do
    case JSV.validate(doc, meta_root, cast: false, cast_formats: false) do
      {:ok, _valid} ->
        :ok

      {:error, validation_error} ->
        summary = summarize_meta_error(validation_error, label)
        {:error, {:invalid_schema, summary}}
    end
  end

  defp summarize_meta_error(validation_error, label) do
    short = sanitize_uri(label)

    case map_validation_error(validation_error, 1) do
      [%Error{instance_path: path, keyword: kw}] ->
        loc = if path == "", do: "#", else: path
        truncate_diagnostic("schema #{short} violates Draft 2020-12 at #{loc} (#{kw})")

      _other ->
        truncate_diagnostic("schema #{short} violates Draft 2020-12 meta-schema")
    end
  end

  defp build_jsv(%{root: bool}, _formats) when is_boolean(bool) do
    {:ok, JSV.build!(bool)}
  end

  defp build_jsv(prepared, formats) do
    jsv_opts = [
      default_meta: @dialect_https,
      formats: formats,
      atoms: false,
      warnings: :silence,
      resolver: {RegistryResolver, schemas: prepared.registry},
      vocabularies: custom_vocabularies()
    ]

    try do
      ctx = JSV.build_init!(jsv_opts)
      {root_key, _normal, ctx} = JSV.build_add!(ctx, prepared.root)
      {^root_key, ctx} = JSV.build_key!(ctx, root_key)
      ctx = build_unused_defs(ctx, root_key, prepared.def_pointers)
      root = JSV.to_root!(ctx, root_key)

      if root.has_casts do
        {:error, {:disallowed_keyword, "x-jsv-cast"}}
      else
        {:ok, root}
      end
    rescue
      error in JSV.BuildError ->
        {:error, {:invalid_schema, format_build_error(error)}}

      error ->
        msg = truncate_diagnostic("schema build failed: #{inspect(error.__struct__)}")
        {:error, {:invalid_schema, msg}}
    catch
      :throw, {:ab_schema_unresolved_ref, uri} ->
        msg = truncate_diagnostic("unresolved schema reference: #{sanitize_uri(uri)}")
        {:error, {:invalid_schema, msg}}
    end
  end

  # JSV builds only reachable subschemas. Building every `$defs` and
  # `definitions` entry up front makes a broken reference fail at compile.
  defp build_unused_defs(ctx, root_key, def_pointers) do
    Enum.reduce(def_pointers, ctx, fn {base, segments}, acc_ctx ->
      ns = if base == :root, do: root_key, else: base
      {_key, next_ctx} = JSV.build_key!(acc_ctx, JSV.Ref.pointer!(segments, ns))
      next_ctx
    end)
  end

  defp custom_vocabularies do
    %{
      "https://json-schema.org/draft/2020-12/vocab/validation" => ValidationVocabulary,
      "https://json-schema.org/draft/2020-12/vocab/applicator" => ApplicatorVocabulary
    }
  end

  # Never leak raw schema maps, registry contents, credentials, or query strings
  # in build diagnostics.
  defp format_build_error(%JSV.BuildError{reason: reason, build_path: path}) do
    loc = if is_binary(path) and byte_size(path) > 0, do: " at #{sanitize_uri(path)}", else: ""
    summary = summarize_build_reason(reason)
    truncate_diagnostic("#{summary}#{loc}")
  end

  defp summarize_build_reason({:invalid_pattern, _details}) do
    "invalid regular expression pattern"
  end

  defp summarize_build_reason({:invalid_docpath, _path, _raw, _r}) do
    "unresolved JSON pointer reference"
  end

  defp summarize_build_reason({:unresolved, _key}), do: "unresolved schema reference"
  defp summarize_build_reason({:invalid_sub_schema, _path, _val}), do: "invalid subschema value"
  defp summarize_build_reason({:invalid_id, _val}), do: "invalid $id value"
  defp summarize_build_reason({:invalid_id_fragment, _val}), do: "invalid $id fragment"
  defp summarize_build_reason({:invalid_anchor, kw, _val}), do: "invalid #{kw} value"
  defp summarize_build_reason({:invalid_type, _val}), do: "invalid type keyword"
  defp summarize_build_reason({:invalid_number, _val}), do: "invalid numeric constraint"
  defp summarize_build_reason({:invalid_integer, _val}), do: "invalid integer constraint"
  defp summarize_build_reason({:duplicate_resolution, _k}), do: "duplicate schema identifier"
  defp summarize_build_reason({:resolver_error, _errs}), do: "unresolved external reference"
  defp summarize_build_reason({tag, _}) when is_atom(tag), do: "schema build error (#{tag})"
  defp summarize_build_reason(reason) when is_binary(reason), do: reason
  defp summarize_build_reason(reason) when is_atom(reason), do: "schema build error (#{reason})"
  defp summarize_build_reason(_other), do: "invalid JSON Schema"

  defp sanitize_uri(uri) when is_binary(uri) do
    sanitized =
      case URI.parse(uri) do
        %URI{scheme: scheme} = parsed when is_binary(scheme) ->
          %URI{parsed | userinfo: nil, query: nil, fragment: nil}
          |> URI.to_string()

        _other ->
          uri |> String.split("?", parts: 2) |> hd()
      end

    truncate_diagnostic(sanitized, 128)
  end

  defp sanitize_uri(_other), do: "<non-string>"

  defp truncate_diagnostic(text, limit \\ @max_diagnostic_bytes)
       when is_binary(text) and is_integer(limit) and limit >= 3 do
    if byte_size(text) <= limit do
      text
    else
      take_utf8_bytes(text, limit - 3, []) <> "..."
    end
  end

  defp take_utf8_bytes(<<cp::utf8, rest::binary>>, budget, acc) do
    char = <<cp::utf8>>
    size = byte_size(char)

    if size <= budget do
      take_utf8_bytes(rest, budget - size, [char | acc])
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp take_utf8_bytes(_rest, _budget, acc) do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  # --- Error Mapping ---

  defp map_validation_error(validation_error, max_errors) do
    trimmed = trim_validation_error(validation_error, max_errors)
    normalized = JSV.normalize_error(trimmed, keys: :strings)
    {collected, _remaining} = collect_normalized_errors(normalized, [], max_errors)

    case collected do
      [] ->
        [Error.new("", "", "validation", "validation failed", %{})]

      errors ->
        Enum.reverse(errors)
    end
  end

  defp trim_validation_error(%JSV.ValidationError{errors: errors} = err, max_errors)
       when is_list(errors) do
    {trimmed, _rem} = trim_raw_errors(errors, max_errors * 4, [])
    %{err | errors: trimmed}
  end

  defp trim_validation_error(other, _max_errors), do: other

  defp trim_raw_errors([], rem, acc), do: {Enum.reverse(acc), rem}
  defp trim_raw_errors(_list, rem, acc) when rem <= 0, do: {Enum.reverse(acc), 0}

  defp trim_raw_errors([%JSV.Validator.Error{args: args} = e | rest], rem, acc) do
    {trimmed_args, next_rem} = trim_error_args(args, rem - 1)
    trim_raw_errors(rest, next_rem, [%{e | args: trimmed_args} | acc])
  end

  defp trim_raw_errors([other | rest], rem, acc) do
    trim_raw_errors(rest, rem - 1, [other | acc])
  end

  defp trim_error_args(args, rem) when is_list(args) do
    Enum.map_reduce(args, rem, fn
      {:invalidated, branches}, r ->
        {trimmed_branches, next_r} = trim_invalidated(branches, r, [])
        {{:invalidated, trimmed_branches}, next_r}

      {:validated, [{_index, {_schema, _data, _eval}} | _] = branches}, r ->
        trimmed = Enum.take(branches, r)
        {{:validated, trimmed}, r - length(trimmed)}

      {key, [%JSV.Validator.Error{} | _] = sub}, r ->
        {trimmed_sub, next_r} = trim_raw_errors(sub, r, [])
        {{key, trimmed_sub}, next_r}

      pair, r ->
        {pair, r}
    end)
  end

  defp trim_error_args(args, rem), do: {args, rem}

  defp trim_invalidated([], rem, acc), do: {Enum.reverse(acc), rem}
  defp trim_invalidated(_branches, 0, acc), do: {Enum.reverse(acc), 0}

  defp trim_invalidated([{index, errors} | rest], rem, acc) do
    {trimmed, next_rem} = trim_raw_errors(errors, rem - 1, [])
    trim_invalidated(rest, next_rem, [{index, trimmed} | acc])
  end

  defp collect_normalized_errors(_unit, acc, 0), do: {acc, 0}
  defp collect_normalized_errors(%{"valid" => true}, acc, remaining), do: {acc, remaining}

  defp collect_normalized_errors(%{} = unit, acc, remaining) do
    instance_path = normalize_instance_pointer(Map.get(unit, "instanceLocation", ""))
    schema_path = normalize_schema_location(Map.get(unit, "schemaLocation", ""))
    eval_path = normalize_instance_pointer(Map.get(unit, "evaluationPath", ""))

    {acc, remaining} =
      case Map.get(unit, "errors") do
        list when is_list(list) ->
          collect_error_items(list, instance_path, schema_path, eval_path, acc, remaining)

        _other ->
          {acc, remaining}
      end

    case Map.get(unit, "details") do
      nested when is_list(nested) and remaining > 0 ->
        collect_unit_list(nested, acc, remaining)

      _other ->
        {acc, remaining}
    end
  end

  defp collect_normalized_errors(_other, acc, remaining), do: {acc, remaining}

  defp collect_unit_list([], acc, remaining), do: {acc, remaining}
  defp collect_unit_list(_units, acc, 0), do: {acc, 0}

  defp collect_unit_list([unit | rest], acc, remaining) do
    {next_acc, next_rem} = collect_normalized_errors(unit, acc, remaining)
    collect_unit_list(rest, next_acc, next_rem)
  end

  defp collect_error_items([], _inst, _schema, _eval, acc, remaining), do: {acc, remaining}
  defp collect_error_items(_items, _inst, _schema, _eval, acc, 0), do: {acc, 0}

  defp collect_error_items([err_item | rest], inst_path, schema_path, eval_path, acc, remaining) do
    next_acc = [build_error(inst_path, schema_path, eval_path, err_item) | acc]
    next_rem = remaining - 1
    {next_acc, next_rem} = collect_nested_details(err_item, next_acc, next_rem)
    collect_error_items(rest, inst_path, schema_path, eval_path, next_acc, next_rem)
  end

  defp collect_nested_details(%{"details" => nested}, acc, remaining)
       when is_list(nested) and remaining > 0 do
    collect_unit_list(nested, acc, remaining)
  end

  defp collect_nested_details(_other, acc, remaining), do: {acc, remaining}

  defp build_error(instance_path, schema_path, eval_path, %{} = err_item) do
    keyword = err_item |> Map.get("kind", "validation") |> to_keyword_string()
    message = err_item |> Map.get("message", "validation failed") |> to_message_string()

    base_details =
      err_item
      |> Map.drop(["kind", "message", "details"])
      |> json_safe()

    details =
      if eval_path != "" do
        Map.put(base_details, "evaluation_path", eval_path)
      else
        base_details
      end

    Error.new(instance_path, schema_path, keyword, message, details)
  end

  defp build_error(instance_path, schema_path, _eval_path, other) do
    Error.new(instance_path, schema_path, "validation", inspect(other), %{})
  end

  defp normalize_instance_pointer("#"), do: ""
  defp normalize_instance_pointer("#/" <> rest), do: "/" <> rest
  defp normalize_instance_pointer(path) when is_binary(path), do: path
  defp normalize_instance_pointer(_other), do: ""

  # Keep local schema pointers as RFC 6901 strings ("", "/$defs/base") and
  # retain full resource URIs for external schemas ("https://...#/$defs/x").
  defp normalize_schema_location("#"), do: ""
  defp normalize_schema_location("#/" <> rest), do: "/" <> rest
  defp normalize_schema_location(path) when is_binary(path), do: path
  defp normalize_schema_location(_other), do: ""

  defp to_keyword_string(kind) when is_binary(kind), do: kind
  defp to_keyword_string(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp to_keyword_string(kind), do: inspect(kind)

  defp to_message_string(msg) when is_binary(msg), do: msg
  defp to_message_string(msg), do: inspect(msg)

  defp json_safe(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value
  defp json_safe(value) when is_binary(value), do: value
  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)

  defp json_safe(value) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {k, v} -> {to_keyword_string(k), json_safe(v)} end)
  end

  defp json_safe(value), do: inspect(value)
end
