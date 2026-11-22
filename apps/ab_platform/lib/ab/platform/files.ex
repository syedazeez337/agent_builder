defmodule AB.Platform.Files do
  @moduledoc """
  Staged file publication and reads that tolerate a Windows replacement gap.

  Writes stage in the destination directory. They flush the staged bytes
  before publication. Directory entries depend on filesystem crash recovery.
  A crash or an exhausted cleanup retry can leave a staging file.

  On Unix, the process umask determines the mode of the empty staging file
  until its permissions are restricted. Use an owner-only directory for
  writes where other users must be unable to open the stage.

  ## Telemetry

  * `[:ab, :platform, :files, :publish]` fires once per write. Measurements
    include `:duration` in native time units. Metadata includes `:operation`
    (`:replace` or `:new`), `:outcome` (`:ok` or `:error`) and `:reason`
    on error.
  * `[:ab, :platform, :files, :read]` fires once per read with the same
    measurements and metadata, using `:read` as the operation.
  * `[:ab, :platform, :files, :retry]` fires before each retry. Measurements
    include the one-based `:attempt` and `:delay_ms`. Metadata includes
    `:os`, `:reason` and `:operation` (`:read`, `:destination_stat`,
    `:stage_open`, `:replace`, `:new` or `:stage_cleanup`).
  * `[:ab, :platform, :files, :cleanup_failed]` fires when a staging file
    could not be removed. Measurements include `:count` set to 1. Metadata
    includes the publication `:operation` and `:reason`.
  """

  require Logger

  alias AB.Platform.Files.Adapter
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Platform.Retry

  @max_retries 8
  @max_delay_ms 250

  @type options :: [retries: 0..8, delay_ms: 0..250, adapter: Adapter.t()]
  @type read_options :: options()
  @type reason ::
          File.posix()
          | :invalid_path
          | :invalid_data
          | :invalid_options
          | {:hard_links_unavailable, File.posix()}

  @doc """
  Stages and replaces a file, returning its absolute path.

  On Unix, a replaced regular file keeps its read, write and execute mode bits.
  Other metadata comes from the staged file. OTP may briefly remove the
  destination during replacement on Windows. A directory or filesystem root
  returns `{:error, :eisdir}` before staging.

  On Windows, opening the stage, publishing it and cleaning it up can each
  retry `:eacces` and `:ebusy`. The retry options are the same as for `read/2`.
  """
  @spec write(String.t(), iodata(), options()) :: {:ok, String.t()} | {:error, reason()}
  def write(path, data, opts \\ []), do: publish(path, data, :replace, opts)

  @doc """
  Publishes a complete new file without replacing an existing destination.

  Publication uses a hard link in the same directory. A filesystem that
  rejects hard links as unsupported or disallowed returns
  `{:error, {:hard_links_unavailable, reason}}` and leaves the destination
  untouched. An existing destination returns `{:error, :eexist}`.
  A directory or filesystem root returns `{:error, :eisdir}` before staging.
  The retry options are the same as for `write/3`.
  New files created by either write function are owner-only on Unix.
  """
  @spec write_new(String.t(), iodata(), options()) :: {:ok, String.t()} | {:error, reason()}
  def write_new(path, data, opts \\ []), do: publish(path, data, :new, opts)

  @doc """
  Reads file bytes. Windows retries a missing file or a sharing violation
  (`:enoent`, `:eacces` or `:ebusy`), with delays of 10, 20, 40 and 80 ms by
  default. Use `retries: 0` when probing optional files to skip the 150 ms
  wait for a missing Windows file. Unix reads once by default and only
  retries `:enoent` if enabled.

  Set `:retries` from 0 to 8 and the starting `:delay_ms` from 0 to 250.
  Each delay doubles up to 250 ms. Pass an `:adapter` to substitute the OS,
  filesystem operations or the sleep function.
  """
  @spec read(String.t(), read_options()) :: {:ok, binary()} | {:error, reason()}
  def read(path, opts \\ []) do
    started = System.monotonic_time()

    result =
      with {:ok, path} <- PlatformPath.normalize(path),
           {:ok, options} <- retry_options(opts) do
        retry(fn -> options.adapter.read.(path) end, :read, options)
      end

    report_completion(:read, :read, started, result)
  end

  defp publish(path, data, operation, opts) do
    started = System.monotonic_time()
    result = stage_and_publish(path, data, operation, opts)
    report_completion(:publish, operation, started, result)
  end

  defp report_completion(event, operation, started, result) do
    duration = System.monotonic_time() - started

    metadata =
      case result do
        {:ok, _} ->
          %{operation: operation, outcome: :ok}

        {:error, reason} ->
          metadata = %{operation: operation, outcome: :error, reason: reason}
          Logger.debug("Platform file operation failed", Map.put(metadata, :rung, 1))
          metadata
      end

    :telemetry.execute([:ab, :platform, :files, event], %{duration: duration}, metadata)
    result
  end

  defp stage_and_publish(path, data, operation, opts) do
    with {:ok, path} <- PlatformPath.normalize(path),
         :ok <- reject_root(path),
         :ok <- validate_data(data),
         {:ok, retry_options} <- retry_options(opts),
         {:ok, mode} <- publication_mode(path, operation, retry_options) do
      temp = Path.join(Path.dirname(path), ".ab-write-" <> random_suffix())
      adapter = retry_options.adapter
      open = fn -> adapter.open.(temp, [:write, :binary, :raw, :exclusive]) end

      with {:ok, file} <- retry(open, :stage_open, retry_options) do
        try do
          with :ok <- write_and_close(file, temp, data, mode, adapter),
               :ok <- commit(operation, temp, path, retry_options) do
            {:ok, path}
          end
        after
          cleanup_stage(temp, operation, retry_options)
        end
      end
    end
  end

  defp write_and_close(file, temp, data, mode, adapter) do
    try do
      stage(file, temp, data, mode, adapter)
    catch
      kind, reason ->
        adapter.close.(file)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        closed = adapter.close.(file)
        with :ok <- result, do: closed
    end
  end

  defp stage(file, temp, data, mode, adapter) do
    initial_mode = if is_nil(mode), do: nil, else: 0o600
    final_mode = if mode != initial_mode, do: mode

    with :ok <- chmod(adapter, temp, initial_mode),
         :ok <- adapter.write.(file, data),
         :ok <- chmod(adapter, temp, final_mode) do
      adapter.sync.(file)
    end
  end

  defp reject_root(path) do
    if PlatformPath.root?(path), do: {:error, :eisdir}, else: :ok
  end

  defp publication_mode(path, operation, options) do
    default_mode = if options.os == :windows, do: nil, else: 0o600

    case retry(fn -> options.adapter.lstat.(path) end, :destination_stat, options) do
      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, %File.Stat{}} when operation == :new ->
        {:error, :eexist}

      {:ok, %File.Stat{type: :regular, mode: mode}} when options.os != :windows ->
        {:ok, Bitwise.band(mode, 0o777)}

      {:ok, %File.Stat{}} ->
        {:ok, default_mode}

      {:error, :enoent} ->
        {:ok, default_mode}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp chmod(_adapter, _temp, nil), do: :ok
  defp chmod(adapter, temp, mode), do: adapter.chmod.(temp, mode)

  defp commit(:replace, temp, path, options) do
    retry(fn -> options.adapter.rename.(temp, path) end, :replace, options)
  end

  defp commit(:new, temp, path, options) do
    case retry(fn -> options.adapter.link.(temp, path) end, :new, options) do
      {:error, reason} when reason in [:enotsup, :eopnotsupp, :enosys, :eperm] ->
        {:error, {:hard_links_unavailable, reason}}

      # OTP maps Windows ERROR_INVALID_FUNCTION to EINVAL.
      {:error, :einval} when options.os == :windows ->
        {:error, {:hard_links_unavailable, :einval}}

      result ->
        result
    end
  end

  defp cleanup_stage(temp, operation, options) do
    case retry(fn -> options.adapter.remove.(temp) end, :stage_cleanup, options) do
      {:error, reason} when reason != :enoent ->
        metadata = %{operation: operation, reason: reason}
        :telemetry.execute([:ab, :platform, :files, :cleanup_failed], %{count: 1}, metadata)
        Logger.warning("Platform staging file cleanup failed", Map.put(metadata, :rung, 1))

      _ ->
        :ok
    end
  end

  defp random_suffix do
    16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  defp validate_data(data) do
    :erlang.iolist_size(data)
    :ok
  rescue
    ArgumentError -> {:error, :invalid_data}
  end

  defp retry_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, [:adapter, :retries, :delay_ms]),
         %Adapter{} = adapter <- Keyword.get(opts, :adapter, %Adapter{}),
         os = adapter.os_family.(),
         default_retries = if(os == :windows, do: 4, else: 0),
         retries when is_integer(retries) and retries in 0..@max_retries <-
           Keyword.get(opts, :retries, default_retries),
         delay_ms when is_integer(delay_ms) and delay_ms in 0..@max_delay_ms <-
           Keyword.get(opts, :delay_ms, 10) do
      {:ok, %{adapter: adapter, os: os, retries: retries, delay_ms: delay_ms}}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp retry(action, operation, options) do
    %{os: os, retries: retries, delay_ms: delay_ms, adapter: adapter} = options
    sharing_errors = if os == :windows, do: [:eacces, :ebusy], else: []
    retryable_errors = if operation == :read, do: [:enoent | sharing_errors], else: sharing_errors

    on_retry = fn reason, attempt, delay ->
      measurements = %{attempt: attempt, delay_ms: delay}
      metadata = %{operation: operation, reason: reason, os: os}
      :telemetry.execute([:ab, :platform, :files, :retry], measurements, metadata)

      Logger.debug(
        "Platform file operation retry",
        Map.merge(metadata, measurements) |> Map.put(:rung, 1)
      )
    end

    Retry.run(action, retryable_errors, retries, delay_ms, adapter.sleep, on_retry)
  end
end
