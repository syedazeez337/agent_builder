defmodule AB.Tools.Parser do
  @moduledoc """
  Deterministic, Postel-compliant input normalizer ("Parse, Don't Validate")
  executed before strict JSV schema validation (#143).

  Absorbs harmless LLM serialization drift at the outer syntax boundary
  (stringified integers/booleans, known key aliases, commentary keys, and
  metacharacter-free space-separated argv in `shell`) while leaving the inner
  security boundary (`AB.Tools.Policy`, `PathGuard`, `Redact`, `AB.Journal`)
  100% fail-closed.

  Never creates atoms dynamically from input.
  """

  alias AB.Observe.Telemetry
  alias AB.Tools.Tool.Entry

  @commentary_keys MapSet.new(["description", "explanation", "reason", "thought"])

  @tool_aliases %{
    "read_file" => %{
      "file_path" => "path",
      "file" => "path",
      "line_start" => "start_line",
      "offset" => "start_line",
      "line_end" => "end_line"
    },
    "edit_file" => %{
      "file_path" => "path",
      "file" => "path",
      "old_text" => "old_string",
      "old_str" => "old_string",
      "search" => "old_string",
      "new_text" => "new_string",
      "new_str" => "new_string",
      "replace" => "new_string"
    },
    "create_file" => %{
      "file_path" => "path",
      "file" => "path"
    },
    "write_file" => %{
      "file_path" => "path",
      "file" => "path"
    },
    "search" => %{
      "pattern" => "query",
      "regex" => "query",
      "text" => "query",
      "dir" => "path",
      "directory" => "path",
      "root" => "path"
    },
    "list_files" => %{
      "dir" => "path",
      "directory" => "path",
      "root" => "path"
    },
    "shell" => %{
      "workdir" => "cwd",
      "working_directory" => "cwd",
      "cmd" => "command"
    },
    "bash" => %{
      "cmd" => "command",
      "timeout" => "timeout_s"
    }
  }

  @shell_metachars ["|", "&", ";", ">", "<", "`", "$", "\n", "\r"]

  @doc """
  Normalizes a raw JSON tool argument map against `entry` before strict JSV
  validation. Non-map inputs are returned untouched so JSV reports the type error.
  """
  @spec normalize(Entry.t(), term()) :: term()
  def normalize(%Entry{} = entry, input) when is_map(input) do
    schema = entry.raw_input_schema || %{}
    props = schema_properties(schema)
    required = MapSet.new(Map.get(schema, "required", []))

    {normalized, changes} =
      input
      |> apply_aliases(entry.name, props)
      |> apply_tool_specific(entry.name)
      |> strip_commentary_keys(props)
      |> strip_optional_nulls(required)
      |> coerce_types(props, entry.name)

    if changes > 0 do
      Telemetry.execute(
        [:ab, :tools, :parser, :coerced],
        %{count: changes},
        %{tool: entry.name}
      )
    end

    normalized
  end

  def normalize(_entry, input), do: input

  @doc """
  Splits a metacharacter-free command string into `[program | args]` using a
  pure-Elixir POSIX-subset quote-aware lexer. Returns `:error` if the string
  contains shell operators (`|`, `&`, `;`, `>`, `<`, `` ` ``, `$`, newlines)
  or unclosed quotes.
  """
  @spec split_safe_argv(String.t()) :: {:ok, [String.t()]} | :error
  def split_safe_argv(command) when is_binary(command) do
    if String.contains?(command, @shell_metachars) do
      :error
    else
      do_split_argv(String.trim(command), :normal, [], [], false)
    end
  end

  def split_safe_argv(_), do: :error

  defp schema_properties(%{"properties" => props}) when is_map(props), do: props
  defp schema_properties(_), do: %{}

  defp apply_aliases(input, tool_name, props) do
    aliases = Map.get(@tool_aliases, tool_name, %{})

    Enum.reduce(aliases, {input, 0}, fn {alias_key, target_key}, {acc, count} ->
      if Map.has_key?(acc, alias_key) and not Map.has_key?(acc, target_key) and
           (props == %{} or Map.has_key?(props, target_key)) do
        {val, rest} = Map.pop(acc, alias_key)
        {Map.put(rest, target_key, val), count + 1}
      else
        {acc, count}
      end
    end)
  end

  defp apply_tool_specific({input, count}, "search") do
    if Map.get(input, "path") in [nil, ""] do
      {Map.put(input, "path", "."), count + 1}
    else
      {input, count}
    end
  end

  defp apply_tool_specific({input, count}, "shell") do
    {input, count} =
      case Map.pop(input, "timeout_s") do
        {nil, _} ->
          {input, count}

        {s, rest} when is_integer(s) and s > 0 and not is_map_key(rest, "timeout_ms") ->
          {Map.put(rest, "timeout_ms", s * 1_000), count + 1}

        {s, rest} when is_binary(s) and not is_map_key(rest, "timeout_ms") ->
          case Integer.parse(String.trim(s)) do
            {n, ""} when n > 0 -> {Map.put(rest, "timeout_ms", n * 1_000), count + 1}
            _ -> {input, count}
          end

        _ ->
          {input, count}
      end

    cmd = Map.get(input, "command")
    args = Map.get(input, "args")

    if is_binary(cmd) and String.contains?(cmd, " ") and args in [nil, []] do
      case split_safe_argv(cmd) do
        {:ok, [program | argv]} when program != "" ->
          updated = input |> Map.put("command", program) |> Map.put("args", argv)
          {updated, count + 1}

        _ ->
          {input, count}
      end
    else
      {input, count}
    end
  end

  defp apply_tool_specific({input, count}, "bash") do
    case Map.pop(input, "timeout_ms") do
      {nil, _} ->
        {input, count}

      {ms, rest} when is_integer(ms) and ms > 0 and not is_map_key(rest, "timeout_s") ->
        secs = max(1, min(86_400, div(ms + 999, 1_000)))
        {Map.put(rest, "timeout_s", secs), count + 1}

      _ ->
        {input, count}
    end
  end

  defp apply_tool_specific({input, count}, _tool_name), do: {input, count}

  defp strip_commentary_keys({input, count}, props) do
    Enum.reduce(@commentary_keys, {input, count}, fn key, {acc, c} ->
      if Map.has_key?(acc, key) and not Map.has_key?(props, key) do
        {Map.delete(acc, key), c + 1}
      else
        {acc, c}
      end
    end)
  end

  defp strip_optional_nulls({input, count}, required) do
    Enum.reduce(input, {input, count}, fn
      {key, nil}, {acc, c} ->
        if MapSet.member?(required, key), do: {acc, c}, else: {Map.delete(acc, key), c + 1}

      _pair, acc ->
        acc
    end)
  end

  defp coerce_types({input, count}, props, _tool_name) when map_size(props) == 0,
    do: {input, count}

  defp coerce_types({input, count}, props, tool_name) do
    Enum.reduce(input, {input, count}, fn {key, val}, {acc, c} ->
      prop_schema = Map.get(props, key, %{})

      case Map.get(prop_schema, "type") do
        "integer" ->
          case coerce_integer(val) do
            {:ok, coerced} -> {Map.put(acc, key, coerced), c + 1}
            :noop -> {acc, c}
          end

        "boolean" ->
          case coerce_boolean(val) do
            {:ok, coerced} -> {Map.put(acc, key, coerced), c + 1}
            :noop -> {acc, c}
          end

        "object" ->
          case coerce_json_object(val) do
            {:ok, coerced} -> {Map.put(acc, key, coerced), c + 1}
            :noop -> {acc, c}
          end

        "array" ->
          {list_val, c2} = coerce_json_array(val, prop_schema, c)
          {norm_list, c3} = normalize_array_items(list_val, prop_schema, tool_name, c2)

          if c3 != c do
            {Map.put(acc, key, norm_list), c3}
          else
            {acc, c}
          end

        _ ->
          {acc, c}
      end
    end)
  end

  defp coerce_json_object(val) when is_binary(val) do
    case JSON.decode(String.trim(val)) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :noop
    end
  end

  defp coerce_json_object(_), do: :noop

  defp coerce_json_array(val, prop_schema, count) when is_binary(val) do
    trimmed = String.trim(val)

    case JSON.decode(trimmed) do
      {:ok, list} when is_list(list) ->
        {list, count + 1}

      _ ->
        if get_in(prop_schema, ["items", "type"]) == "string" and trimmed != "" do
          case split_safe_argv(trimmed) do
            {:ok, tokens} when tokens != [] -> {tokens, count + 1}
            _ -> {[val], count + 1}
          end
        else
          {val, count}
        end
    end
  end

  defp coerce_json_array(val, _prop_schema, count), do: {val, count}

  defp normalize_array_items(
         items,
         %{"items" => %{"type" => "object"} = item_schema},
         tool_name,
         count
       )
       when is_list(items) do
    item_props = schema_properties(item_schema)
    item_req = MapSet.new(Map.get(item_schema, "required", []))

    {rev, final_c} =
      Enum.reduce(items, {[], count}, fn
        item, {acc, c} when is_map(item) ->
          {norm, c1} =
            item
            |> apply_aliases(tool_name, item_props)
            |> strip_commentary_keys(item_props)
            |> strip_optional_nulls(item_req)
            |> coerce_types(item_props, tool_name)

          {[norm | acc], c + c1}

        other, {acc, c} ->
          {[other | acc], c}
      end)

    {Enum.reverse(rev), final_c}
  end

  defp normalize_array_items(items, _prop_schema, _tool_name, count), do: {items, count}

  defp coerce_integer(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> {:ok, n}
      _ -> :noop
    end
  end

  defp coerce_integer(val) when is_float(val) do
    truncated = trunc(val)
    if val == truncated, do: {:ok, truncated}, else: :noop
  end

  defp coerce_integer(_), do: :noop

  defp coerce_boolean("true"), do: {:ok, true}
  defp coerce_boolean("false"), do: {:ok, false}
  defp coerce_boolean(_), do: :noop

  defp do_split_argv("", :normal, [], acc, false), do: {:ok, Enum.reverse(acc)}

  defp do_split_argv("", :normal, cur, acc, _in_tok) do
    token = cur |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, Enum.reverse([token | acc])}
  end

  defp do_split_argv("", _quote_mode, _cur, _acc, _in_tok), do: :error

  defp do_split_argv(<<?\s, rest::binary>>, :normal, [], acc, false) do
    do_split_argv(rest, :normal, [], acc, false)
  end

  defp do_split_argv(<<?\t, rest::binary>>, :normal, [], acc, false) do
    do_split_argv(rest, :normal, [], acc, false)
  end

  defp do_split_argv(<<ch, rest::binary>>, :normal, cur, acc, true) when ch in [?\s, ?\t] do
    token = cur |> Enum.reverse() |> IO.iodata_to_binary()
    do_split_argv(rest, :normal, [], [token | acc], false)
  end

  defp do_split_argv(<<?', rest::binary>>, :normal, cur, acc, _in_tok) do
    do_split_argv(rest, :single, cur, acc, true)
  end

  defp do_split_argv(<<?', rest::binary>>, :single, cur, acc, _in_tok) do
    do_split_argv(rest, :normal, cur, acc, true)
  end

  defp do_split_argv(<<?", rest::binary>>, :normal, cur, acc, _in_tok) do
    do_split_argv(rest, :double, cur, acc, true)
  end

  defp do_split_argv(<<?", rest::binary>>, :double, cur, acc, _in_tok) do
    do_split_argv(rest, :normal, cur, acc, true)
  end

  defp do_split_argv(<<?\\, escaped, rest::binary>>, :double, cur, acc, _in_tok) do
    do_split_argv(rest, :double, [<<escaped>> | cur], acc, true)
  end

  defp do_split_argv(<<ch, rest::binary>>, mode, cur, acc, _in_tok) do
    do_split_argv(rest, mode, [<<ch>> | cur], acc, true)
  end
end
