defmodule AB.Tools.FileCache do
  @moduledoc """
  Supervised ETS zero-copy file content cache validated by `mtime` and `size` (#144).

  Stores ref-counted binaries in a public `:set` ETS table with
  `read_concurrency: true` so parallel `read_file` and `edit_file` tasks share
  large file buffers without GenServer bottlenecks or binary copying.
  """

  use GenServer

  alias AB.Observe.{Label, Telemetry}
  alias AB.Tools.Native.PathGuard

  @table __MODULE__
  @max_entries 512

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
    with true <- table_ready?(),
         {:ok, %{mtime: mtime, size: size}} <- File.stat(canonical_path, time: :posix),
         true <- size <= max_bytes do
      case :ets.lookup(@table, canonical_path) do
        [{^canonical_path, ^mtime, ^size, bytes}] ->
          Telemetry.execute([:ab, :tools, :cache, :hit], %{bytes: size}, %{})
          {:ok, bytes}

        _ ->
          case PathGuard.read_bounded(canonical_path, max_bytes) do
            {:ok, bytes} ->
              maybe_put(canonical_path, mtime, byte_size(bytes), bytes)
              {:ok, bytes}

            error ->
              error
          end
      end
    else
      _ -> PathGuard.read_bounded(canonical_path, max_bytes)
    end
  end

  @doc "Invalidates any cached entry for `canonical_path`."
  @spec invalidate(String.t()) :: :ok
  def invalidate(canonical_path) when is_binary(canonical_path) do
    if table_ready?(), do: :ets.delete(@table, canonical_path)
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

  defp maybe_put(path, mtime, size, bytes) do
    if :ets.info(@table, :size) >= @max_entries do
      :ets.delete_all_objects(@table)
    end

    :ets.insert(@table, {path, mtime, size, bytes})
  rescue
    ArgumentError -> :ok
  end
end
