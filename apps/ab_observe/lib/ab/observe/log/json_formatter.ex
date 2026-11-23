defmodule AB.Observe.Log.JSONFormatter do
  @moduledoc """
  An OTP `:logger` formatter that writes one JSON object per line.

  Each line ends with `\\n` on every OS and has these fields:

  * `"time"` - RFC 3339 UTC timestamp with microseconds.
  * `"level"` - the level as a string.
  * `"msg"` - the message, truncated to `:max_message_bytes`.
  * the selected metadata keys, such as `"rung"`, `"run"` and `"agent"`.

  The formatter never raises on hostile input. Terms that JSON cannot
  represent (pids, references, tuples, invalid UTF-8) are rendered with
  `inspect/2` under size limits, and nesting deeper than `:max_depth` is
  cut off.

  Use it with any handler:

      :logger.add_handler(:json, :logger_std_h, %{
        formatter: AB.Observe.Log.JSONFormatter.new(metadata: [:rung, :run])
      })
  """

  @default_metadata [:rung, :run, :agent, :pid, :mfa]
  @reserved ["time", "level", "msg"]
  @metadata_bytes 4096

  @type config :: %{
          metadata: :all | [atom()],
          max_message_bytes: pos_integer(),
          max_depth: pos_integer()
        }
  @type options :: [
          metadata: :all | [atom()],
          max_message_bytes: pos_integer(),
          max_depth: pos_integer()
        ]

  @doc """
  Builds a `{module, config}` formatter tuple for `:logger`.

  Options: `:metadata` (`:all` or a list of keys, default
  `#{inspect(@default_metadata)}`), `:max_message_bytes` (default 8192) and
  `:max_depth` (default 8). Raises `ArgumentError` on invalid options.
  """
  @spec new(options()) :: {module(), config()}
  def new(opts \\ []) do
    config =
      opts
      |> Keyword.validate!(metadata: @default_metadata, max_message_bytes: 8192, max_depth: 8)
      |> Map.new()

    case check_config(config) do
      :ok -> {__MODULE__, config}
      {:error, _} -> raise ArgumentError, "invalid JSON formatter options: #{inspect(opts)}"
    end
  end

  @doc "Validates a formatter config. Called by `:logger`."
  @spec check_config(term()) :: :ok | {:error, term()}
  def check_config(%{metadata: metadata, max_message_bytes: bytes, max_depth: depth} = config)
      when map_size(config) == 3 and is_integer(bytes) and bytes > 0 and is_integer(depth) and
             depth > 0 do
    if metadata == :all or metadata_keys?(metadata),
      do: :ok,
      else: {:error, {:invalid_formatter_config, config}}
  end

  def check_config(config), do: {:error, {:invalid_formatter_config, config}}

  defp metadata_keys?(keys) when length(keys) >= 0, do: Enum.all?(keys, &is_atom/1)
  defp metadata_keys?(_keys), do: false

  @doc "Formats one `:logger` event as a JSON line. Called by `:logger`."
  @spec format(:logger.log_event(), config()) :: iodata()
  def format(%{level: level, msg: msg, meta: meta}, config) do
    fields =
      meta
      |> select(config.metadata)
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        key = key_string(key)

        if key in @reserved,
          do: acc,
          else: Map.put(acc, key, json_safe(value, config.max_depth))
      end)
      |> Map.put("time", timestamp(meta))
      |> Map.put("level", Atom.to_string(level))
      |> Map.put("msg", message(msg, meta, config))

    [JSON.encode!(fields), ?\n]
  end

  defp select(meta, :all), do: Map.to_list(meta)
  defp select(meta, keys), do: Enum.flat_map(keys, &fetch(meta, &1))

  defp fetch(meta, key) do
    case meta do
      %{^key => value} -> [{key, value}]
      _ -> []
    end
  end

  defp timestamp(%{time: time}) when is_integer(time) do
    time
    |> :calendar.system_time_to_rfc3339(unit: :microsecond, offset: ~c"Z")
    |> List.to_string()
  end

  defp timestamp(_meta), do: timestamp(%{time: :os.system_time(:microsecond)})

  defp message(msg, meta, config) do
    msg
    |> render(meta, config)
    |> to_utf8()
    |> truncate(config.max_message_bytes)
  end

  defp render({:string, chardata}, _meta, _config), do: chardata

  defp render({:report, report}, %{report_cb: cb}, _config) when is_function(cb, 1),
    do: callback(cb, report)

  defp render({:report, report}, %{report_cb: cb}, config) when is_function(cb, 2) do
    options = %{depth: config.max_depth, chars_limit: config.max_message_bytes, single_line: true}
    safely(fn -> cb.(report, options) end, report)
  end

  defp render({:report, report}, _meta, _config),
    do: inspect(report, limit: 50, printable_limit: 4096)

  defp render({format, args}, _meta, _config),
    do: safely(fn -> :io_lib.format(format, args) end, {format, args})

  defp callback(cb, report) do
    safely(
      fn ->
        {format, args} = cb.(report)
        :io_lib.format(format, args)
      end,
      report
    )
  end

  defp safely(fun, fallback) do
    fun.()
  rescue
    _ -> inspect(fallback, limit: 50, printable_limit: 4096)
  catch
    _, _ -> inspect(fallback, limit: 50, printable_limit: 4096)
  end

  defp to_utf8(chardata) do
    case :unicode.characters_to_binary(chardata) do
      binary when is_binary(binary) -> binary
      _ -> inspect(chardata, limit: 50, printable_limit: 4096)
    end
  rescue
    ArgumentError -> inspect(chardata, limit: 50, printable_limit: 4096)
  end

  defp truncate(binary, limit) when byte_size(binary) <= limit, do: binary

  defp truncate(binary, limit) do
    binary |> binary_part(0, limit) |> valid_prefix() |> Kernel.<>("...")
  end

  # Cutting at a byte limit can split a multi-byte character; drop the tail.
  defp valid_prefix(binary) do
    if String.valid?(binary),
      do: binary,
      else: valid_prefix(binary_part(binary, 0, byte_size(binary) - 1))
  end

  defp json_safe(value, _depth) when is_nil(value) or is_boolean(value) or is_number(value),
    do: value

  defp json_safe(value, depth) when is_binary(value) do
    if String.valid?(value),
      do: truncate(value, @metadata_bytes),
      else: short_inspect(value, depth)
  end

  defp json_safe(value, _depth) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(_value, 0), do: "..."

  defp json_safe(value, depth) when is_list(value) do
    if value != [] and List.ascii_printable?(value, @metadata_bytes) do
      bounded_charlist(value)
    else
      case list_prefix(value, 100, []) do
        {:ok, prefix} -> Enum.map(prefix, &json_safe(&1, depth - 1))
        :improper -> short_inspect(value, depth)
      end
    end
  end

  defp json_safe(value, depth) when is_map(value) and not is_struct(value) do
    value
    |> Enum.take(100)
    |> Map.new(fn {key, item} -> {key_string(key), json_safe(item, depth - 1)} end)
  end

  defp json_safe(value, depth), do: short_inspect(value, depth)

  # The printability check covers only the prefix. Never convert the unchecked tail.
  defp bounded_charlist(value) do
    {prefix, tail} = Enum.split(value, @metadata_bytes)
    binary = :erlang.list_to_binary(prefix)
    if tail == [], do: binary, else: truncate(binary, @metadata_bytes - 3)
  end

  defp key_string(key) when is_atom(key), do: Atom.to_string(key)

  defp key_string(key) when is_binary(key) do
    if String.valid?(key), do: truncate(key, 256), else: short_inspect(key, 1)
  end

  defp key_string(key), do: short_inspect(key, 1)

  defp short_inspect(value, depth) do
    value
    |> inspect(limit: max(depth, 1) * 10, printable_limit: 1024)
    |> truncate(@metadata_bytes)
  end

  # Check only the portion that can reach the JSON array.
  defp list_prefix(tail, 0, acc) when is_list(tail), do: {:ok, Enum.reverse(acc)}
  defp list_prefix([], _remaining, acc), do: {:ok, Enum.reverse(acc)}

  defp list_prefix([head | tail], remaining, acc),
    do: list_prefix(tail, remaining - 1, [head | acc])

  defp list_prefix(_tail, _remaining, _acc), do: :improper
end
