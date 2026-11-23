defmodule AB.Observe.Log do
  @moduledoc """
  Logger metadata conventions and rotating JSON-lines file handlers.

  ## Metadata

  Every log line and telemetry event in a run or agent context carries:

  * `:rung` - the rung number that owns the code, a non-negative integer.
  * `:run` - the run identifier, a string of at most 128 bytes.
  * `:agent` - the agent identifier, a string of at most 128 bytes.

  Set them once at a process boundary with `put_context/1` or around a block
  with `with_context/2`. `AB.Observe.Telemetry` copies them into event
  metadata. Never put secrets in metadata.

  ## Files

  `add_file_handler/3` installs OTP's `:logger_std_h` with size-based
  rotation and `AB.Observe.Log.JSONFormatter`. Rotation renames `file` to
  `file.0`, `file.0` to `file.1`, and so on, keeping `:max_files` archives.
  The behaviour is the same on Windows, macOS and Linux.
  """

  alias AB.Platform.Path, as: PlatformPath

  @keys [:rung, :run, :agent]
  @max_id_bytes 128

  @type key :: :rung | :run | :agent
  @type context :: %{optional(:rung) => non_neg_integer(), optional(key()) => String.t()}
  @type handler_options :: [
          level: Logger.level() | :all | :none,
          max_bytes: pos_integer(),
          max_files: non_neg_integer(),
          formatter: keyword()
        ]

  @doc "Returns the standard metadata keys: `[:rung, :run, :agent]`."
  @spec keys() :: [key()]
  def keys, do: @keys

  @doc """
  Sets standard metadata in the calling process.

  A `nil` value removes the key. Unknown keys or malformed values raise
  `ArgumentError`, because they are programmer errors.
  """
  @spec put_context(keyword() | map()) :: :ok
  def put_context(context) do
    context |> validate!() |> Logger.metadata()
  end

  @doc "Returns the standard metadata set in the calling process."
  @spec context() :: context()
  def context do
    Logger.metadata()
    |> Keyword.take(@keys)
    |> Map.new()
  end

  @doc """
  Runs `fun` with standard metadata set, then restores the previous Logger
  metadata, even if `fun` raises or exits.
  """
  @spec with_context(keyword() | map(), (-> result)) :: result when result: var
  def with_context(context, fun) when is_function(fun, 0) do
    validated = validate!(context)
    previous = Logger.metadata()
    Logger.metadata(validated)

    try do
      fun.()
    after
      Logger.reset_metadata(previous)
    end
  end

  @doc """
  Adds a `:logger_std_h` handler that writes JSON lines to `path` with
  size-based rotation.

  Options:

  * `:level` - minimum level, default `:info`.
  * `:max_bytes` - rotate when the file exceeds this size, default 10 MiB.
  * `:max_files` - archives to keep, default 5.
  * `:formatter` - options for `AB.Observe.Log.JSONFormatter.new/1`.

  The parent directory must exist. Returns `{:error, reason}` for an invalid
  path, invalid options, or when OTP refuses the handler.
  """
  @spec add_file_handler(atom(), String.t(), handler_options()) :: :ok | {:error, term()}
  def add_file_handler(id, path, opts \\ []) when is_atom(id) do
    with {:ok, path} <- PlatformPath.normalize(path),
         {:ok, opts} <- handler_options(opts),
         {:ok, formatter} <- formatter(opts[:formatter]) do
      config = %{
        level: opts[:level],
        formatter: formatter,
        config: %{
          type: :file,
          file: String.to_charlist(path),
          max_no_bytes: opts[:max_bytes],
          max_no_files: opts[:max_files]
        }
      }

      :logger.add_handler(id, :logger_std_h, config)
    end
  end

  @doc "Removes a handler added with `add_file_handler/3`."
  @spec remove_handler(atom()) :: :ok | {:error, term()}
  def remove_handler(id) when is_atom(id), do: :logger.remove_handler(id)

  @doc """
  Waits until a file handler has written its buffered events to disk.
  """
  @spec sync(atom()) :: :ok | {:error, term()}
  def sync(id) when is_atom(id) do
    :logger_std_h.filesync(id)
  catch
    :exit, reason -> {:error, reason}
  end

  defp handler_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts,
             level: :info,
             max_bytes: 10 * 1024 * 1024,
             max_files: 5,
             formatter: []
           ),
         true <- opts[:level] in [:all, :none | Logger.levels()],
         true <- is_integer(opts[:max_bytes]) and opts[:max_bytes] > 0,
         true <- is_integer(opts[:max_files]) and opts[:max_files] >= 0,
         true <- Keyword.keyword?(opts[:formatter]) do
      {:ok, opts}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp formatter(opts) do
    {:ok, AB.Observe.Log.JSONFormatter.new(opts)}
  rescue
    ArgumentError -> {:error, :invalid_options}
  end

  defp validate!(context) when is_map(context), do: validate!(Map.to_list(context))

  defp validate!(context) when length(context) >= 0 do
    Enum.map(context, fn
      {key, nil} when key in @keys ->
        {key, nil}

      {:rung, rung} when is_integer(rung) and rung >= 0 ->
        {:rung, rung}

      {key, id} when key in [:run, :agent] and is_binary(id) and byte_size(id) <= @max_id_bytes ->
        if String.valid?(id), do: {key, id}, else: invalid!(key, id)

      {key, value} ->
        invalid!(key, value)

      other ->
        raise ArgumentError, "expected a {key, value} pair, got: #{inspect(other)}"
    end)
  end

  defp validate!(other) do
    raise ArgumentError, "expected a keyword list or map, got: #{inspect(other)}"
  end

  defp invalid!(key, value) do
    raise ArgumentError,
          "invalid log context #{inspect(key)}: #{inspect(value, limit: 5, printable_limit: 64)}"
  end
end
