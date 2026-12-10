defmodule AB.Tools.FileCache do
  @moduledoc """
  Supervised ETS zero-copy file content cache validated by `mtime` and `size` (#144).

  Stores ref-counted binaries in a public `:set` ETS table with
  `read_concurrency: true` so parallel `read_file` and `edit_file` tasks share
  large file buffers without GenServer bottlenecks or binary copying.
  """

  use GenServer

  alias AB.Observe.Label
  alias AB.Tools.Native.PathGuard

  @table __MODULE__
  @max_entries 512
  @stat_ttl_ms 500

  @doc "Starts the supervised `AB.Tools.FileCache` table owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Reads up to `max_bytes` from `canonical_path`, serving from ETS when
  `mtime` and `size` match and falling back to `PathGuard.read_bounded/2`.
  """
  @spec read_bounded(String.t(), pos_integer()) :: {:ok, binary()} | {:error, term()}
  def read_bounded(canonical_path, max_bytes)
      when is_binary(canonical_path) and is_integer(max_bytes) and max_bytes > 0 do
    if table_ready?() do
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(@table, canonical_path) do
        [{^canonical_path, _mtime, size, bytes, expires_at}]
        when expires_at > now and size <= max_bytes ->
          {:ok, bytes}

        [{^canonical_path, cached_mtime, cached_size, bytes, _expired}] ->
          case File.stat(canonical_path, time: :posix) do
            {:ok, %{mtime: ^cached_mtime, size: ^cached_size}} when cached_size <= max_bytes ->
              maybe_put_key(canonical_path, cached_mtime, cached_size, bytes, now + @stat_ttl_ms)
              {:ok, bytes}

            {:ok, %{mtime: mtime, size: size}} when size <= max_bytes ->
              load_and_cache(canonical_path, max_bytes, mtime, now)

            {:ok, _stat} ->
              PathGuard.read_bounded(canonical_path, max_bytes)

            {:error, _} ->
              PathGuard.read_bounded(canonical_path, max_bytes)
          end

        _ ->
          case File.stat(canonical_path, time: :posix) do
            {:ok, %{mtime: mtime, size: size}} when size <= max_bytes ->
              load_and_cache(canonical_path, max_bytes, mtime, now)

            _ ->
              PathGuard.read_bounded(canonical_path, max_bytes)
          end
      end
    else
      PathGuard.read_bounded(canonical_path, max_bytes)
    end
  end

  defp load_and_cache(canonical_path, max_bytes, mtime, now) do
    case PathGuard.read_bounded(canonical_path, max_bytes) do
      {:ok, bytes} ->
        maybe_put_key(canonical_path, mtime, byte_size(bytes), bytes, now + @stat_ttl_ms)
        {:ok, bytes}

      error ->
        error
    end
  end

  @doc """
  Reads and token-redacts up to `max_bytes` from `canonical_path`, serving the
  already-redacted UTF-8 text from ETS when `mtime` and `size` match and
  `context` carries no per-context literal credentials (#154).
  """
  @spec read_redacted_text(String.t(), pos_integer(), AB.Tools.Context.t()) ::
          {:ok, binary()} | {:error, term()}
  def read_redacted_text(canonical_path, max_bytes, context)
      when is_binary(canonical_path) and is_integer(max_bytes) and max_bytes > 0 do
    alias AB.Tools.{Context, Native.Lines}

    if Context.credential_values(context) == [] and table_ready?() do
      now = System.monotonic_time(:millisecond)
      key = {:redacted, canonical_path}

      case :ets.lookup(@table, key) do
        [{^key, _mtime, size, redacted, expires_at}]
        when expires_at > now and size <= max_bytes ->
          {:ok, redacted}

        _ ->
          with {:ok, %{mtime: mtime, size: size}} <- File.stat(canonical_path, time: :posix),
               true <- size <= max_bytes do
            case :ets.lookup(@table, key) do
              [{^key, ^mtime, ^size, redacted, _}] ->
                maybe_put_key(key, mtime, size, redacted, now + @stat_ttl_ms)
                {:ok, redacted}

              _ ->
                with {:ok, bytes} <- read_bounded(canonical_path, max_bytes) do
                  if Lines.text_file?(bytes) do
                    redacted = Lines.redact_preserving_lines(bytes, context)
                    maybe_put_key(key, mtime, size, redacted, now + @stat_ttl_ms)
                    {:ok, redacted}
                  else
                    {:error, :binary_file}
                  end
                end
            end
          else
            false -> {:error, :file_too_large}
            {:error, reason} -> {:error, reason}
          end
      end
    else
      with {:ok, bytes} <- read_bounded(canonical_path, max_bytes) do
        if Lines.text_file?(bytes) do
          {:ok, Lines.redact_preserving_lines(bytes, context)}
        else
          {:error, :binary_file}
        end
      end
    end
  end

  @doc "Invalidates any cached entry for `canonical_path`."
  @spec invalidate(String.t()) :: :ok
  def invalidate(canonical_path) when is_binary(canonical_path) do
    if table_ready?() do
      :ets.delete(@table, canonical_path)
      :ets.delete(@table, {:redacted, canonical_path})
    end

    PathGuard.invalidate_cache(canonical_path)
    :ok
  end

  @impl GenServer
  def init(_opts) do
    Label.set(:ab_tools_file_cache)

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      {:read_concurrency, true},
      {:write_concurrency, :auto}
    ])

    {:ok, %{}}
  end

  defp table_ready? do
    :ets.whereis(@table) != :undefined
  end

  defp maybe_put_key(key, mtime, size, value, expires_at) do
    if :ets.info(@table, :size) >= @max_entries do
      :ets.delete_all_objects(@table)
    end

    :ets.insert(@table, {key, mtime, size, value, expires_at})
  rescue
    ArgumentError -> :ok
  end
end
