defmodule AB.Bench.Workspace do
  @moduledoc false

  alias AB.Platform.{Files, Retry}
  alias AB.Platform.Files.Adapter
  alias AB.Platform.Path, as: PlatformPath

  @max_retries 8
  @max_delay_ms 250

  @type options :: [
          adapter: Adapter.t(),
          retries: 0..8,
          delay_ms: 0..250,
          mkdir: (Path.t() -> :ok | {:error, File.posix()}),
          mkdir_p: (Path.t() -> :ok | {:error, File.posix()}),
          rmdir: (Path.t() -> :ok | {:error, File.posix()}),
          rm_rf: (Path.t() -> {:ok, [binary()]} | {:error, File.posix(), binary()})
        ]

  @spec next_path(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def next_path(parent) do
    suffix = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
    PlatformPath.resolve_within(parent, "ab-bench-" <> suffix)
  end

  @spec create_at(Path.t(), options()) :: {:ok, Path.t()} | {:error, term()}
  def create_at(path, opts \\ []) do
    {mkdir, retry_opts} = Keyword.pop(opts, :mkdir, &File.mkdir/1)

    with :ok <- retry_sharing_violation(fn -> mkdir.(path) end, retry_opts) do
      {:ok, path}
    end
  end

  @spec create(Path.t(), options()) :: {:ok, Path.t()} | {:error, term()}
  def create(parent, opts \\ []) do
    with {:ok, path} <- next_path(parent) do
      create_at(path, opts)
    end
  end

  @spec write(Path.t(), Enumerable.t(), options()) :: :ok | {:error, term()}
  def write(root, files, opts \\ []) do
    {mkdir_p, file_opts} = Keyword.pop(opts, :mkdir_p, &File.mkdir_p/1)

    if Keyword.has_key?(file_opts, :adapter) do
      write_durable(root, files, mkdir_p, file_opts)
    else
      write_fast(root, files, mkdir_p, file_opts)
    end
  end

  defp write_durable(root, files, mkdir_p, file_opts) do
    files
    |> Enum.reduce_while({:ok, MapSet.new()}, fn {relative, bytes}, {:ok, dirs} ->
      with {:ok, path} <- PlatformPath.resolve_within(root, relative),
           {:ok, dirs} <- ensure_dir(Path.dirname(path), dirs, mkdir_p, file_opts),
           {:ok, _} <- Files.write(path, bytes, file_opts) do
        {:cont, {:ok, dirs}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _dirs} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Ephemeral benchmark fixtures do not require per-file fsync or atomic temp-file
  # renames. Pre-create unique parent directories once and write files concurrently.
  defp write_fast(root, files, mkdir_p, file_opts) do
    with {:ok, resolved} <- resolve_files(root, files),
         :ok <- ensure_all_dirs(resolved, mkdir_p, file_opts) do
      concurrency = min(System.schedulers_online() * 2, 16)

      resolved
      |> Task.async_stream(
        fn {path, bytes} ->
          retry_sharing_violation(fn -> File.write(path, bytes) end, file_opts)
        end,
        max_concurrency: concurrency,
        ordered: false,
        timeout: 30_000
      )
      |> Enum.reduce_while(:ok, fn
        {:ok, :ok}, :ok -> {:cont, :ok}
        {:ok, {:error, reason}}, :ok -> {:halt, {:error, reason}}
        {:exit, reason}, :ok -> {:halt, {:error, reason}}
      end)
    end
  end

  defp resolve_files(root, files) do
    Enum.reduce_while(files, {:ok, []}, fn {relative, bytes}, {:ok, acc} ->
      case PlatformPath.resolve_within(root, relative) do
        {:ok, path} -> {:cont, {:ok, [{path, bytes} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_all_dirs(resolved, mkdir_p, file_opts) do
    resolved
    |> Enum.map(fn {path, _bytes} -> Path.dirname(path) end)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, MapSet.new()}, fn dir, {:ok, dirs} ->
      case ensure_dir(dir, dirs, mkdir_p, file_opts) do
        {:ok, next_dirs} -> {:cont, {:ok, next_dirs}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _dirs} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec rename(Path.t(), AB.Bench.Fixtures.fixture(), options()) :: :ok | {:error, term()}
  def rename(root, %{rename: %{change: %{from: from, to: to}, source: source}}, opts \\ []) do
    retry_opts = Keyword.delete(opts, :mkdir_p)

    with :ok <- write(root, [{to, source}], opts),
         {:ok, path} <- PlatformPath.resolve_within(root, from) do
      retry_sharing_violation(fn adapter -> adapter.remove.(path) end, retry_opts)
    end
  end

  @spec remove(Path.t(), options()) :: :ok | {:error, term()}
  def remove(path, opts \\ []) do
    {rm_rf, retry_opts} = Keyword.pop(opts, :rm_rf, &File.rm_rf/1)

    retry_sharing_violation(
      fn ->
        case rm_rf.(path) do
          {:ok, _} -> :ok
          {:error, reason, _} -> {:error, reason}
        end
      end,
      retry_opts
    )
  end

  @spec remove_empty(Path.t(), options()) :: :ok | {:error, term()}
  def remove_empty(path, opts \\ []) do
    {rmdir, retry_opts} = Keyword.pop(opts, :rmdir, &File.rmdir/1)

    retry_sharing_violation(
      fn ->
        case rmdir.(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end,
      retry_opts
    )
  end

  defp ensure_dir(dir, dirs, mkdir_p, opts) do
    if MapSet.member?(dirs, dir) do
      {:ok, dirs}
    else
      with :ok <- retry_sharing_violation(fn -> mkdir_p.(dir) end, opts) do
        {:ok, MapSet.put(dirs, dir)}
      end
    end
  end

  defp retry_sharing_violation(action, opts) when is_function(action, 0) do
    retry_sharing_violation(fn _adapter -> action.() end, opts)
  end

  defp retry_sharing_violation(action, opts) when is_function(action, 1) do
    with {:ok, retry} <- retry_options(opts) do
      errors = if retry.os == :windows, do: [:eacces, :ebusy], else: []

      Retry.run(
        fn -> action.(retry.adapter) end,
        errors,
        retry.retries,
        retry.delay_ms,
        retry.adapter.sleep,
        fn _, _, _ -> :ok end
      )
    end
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
end
