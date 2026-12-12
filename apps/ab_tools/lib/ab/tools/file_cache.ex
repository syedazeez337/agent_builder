defmodule AB.Tools.FileCache do
  @moduledoc """
  Supervised ETS zero-copy file content and directory manifest cache (#144, #154).

  Stores ref-counted binaries in a public `:set` ETS table with
  `read_concurrency: true` and `write_concurrency: :auto` so parallel
  `read_file`, `edit_file`, `search`, and `elish` tasks share large file buffers
  without GenServer bottlenecks or binary copying.

  Enforces a 64 MiB byte budget tracked lock-free via `:atomics`, and provides
  singleflight coalescing for cold directory walks so concurrent callers do not
  duplicate filesystem traversals.
  """

  use GenServer

  alias AB.Observe.Label
  alias AB.Tools.Native.PathGuard

  @table __MODULE__
  @dir_table :ab_tools_dir_cache
  @bytes_key {__MODULE__, :bytes_counter}
  @max_entries 16_384
  @max_bytes 64 * 1024 * 1024
  @stat_ttl_ms 2_000
  @dir_ttl_ms 5_000
  @dir_max_entries 256
  @singleflight_timeout_ms 30_000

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

  @doc """
  Fetches a cached directory walk manifest for `key` with lock-free ETS reads
  and singleflight coalescing on cold misses.

  `loader` must return `{:ok, files, truncated?}` or `{:error, reason}`.
  """
  @spec fetch_dir(term(), (-> {:ok, list(), boolean()} | {:error, term()}), keyword()) ::
          {:ok, list(), boolean()} | {:error, term()}
  def fetch_dir(key, loader, opts \\ []) when is_function(loader, 0) and is_list(opts) do
    ttl_ms = Keyword.get(opts, :ttl_ms, @dir_ttl_ms)
    now = System.monotonic_time(:millisecond)

    if dir_table_ready?() do
      case :ets.lookup(@dir_table, key) do
        [{^key, files, truncated?, expires_at}] when expires_at > now ->
          {:ok, files, truncated?}

        _ ->
          fetch_dir_singleflight(key, loader, ttl_ms)
      end
    else
      loader.()
    end
  end

  @doc "Invalidates any cached entry for `canonical_path` and clears directory manifests."
  @spec invalidate(String.t()) :: :ok
  def invalidate(canonical_path) when is_binary(canonical_path) do
    if table_ready?() do
      delete_with_accounting(canonical_path)
      delete_with_accounting({:redacted, canonical_path})
      :ets.delete(@table, {:elish_outline, canonical_path})
    end

    invalidate_dirs()
    PathGuard.invalidate_cache(canonical_path)
    :ok
  end

  @doc "Invalidates all cached directory walk manifests."
  @spec invalidate_dirs() :: :ok
  def invalidate_dirs do
    if dir_table_ready?() do
      :ets.delete_all_objects(@dir_table)
    end

    clear_corpus_terms()
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp clear_corpus_terms do
    for {{__MODULE__, tag, _} = key, _val} <- :persistent_term.get(),
        tag in [:corpus, :tree, :blob_index] do
      :persistent_term.erase(key)
    end

    :ok
  end

  @doc "Clears all cached file contents and directory manifests."
  @spec clear() :: :ok
  def clear do
    if table_ready?() do
      :ets.delete_all_objects(@table)
      reset_bytes_counter()
    end

    invalidate_dirs()
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Returns current cache entry counts and tracked byte footprint."
  @spec stats() :: %{
          entries: non_neg_integer(),
          bytes: non_neg_integer(),
          dir_entries: non_neg_integer()
        }
  def stats do
    entries = if table_ready?(), do: :ets.info(@table, :size) || 0, else: 0
    dir_entries = if dir_table_ready?(), do: :ets.info(@dir_table, :size) || 0, else: 0
    %{entries: entries, bytes: current_bytes(), dir_entries: dir_entries}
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

    :ets.new(@dir_table, [
      :named_table,
      :public,
      :set,
      {:read_concurrency, true},
      {:write_concurrency, :auto}
    ])

    counter = :atomics.new(1, signed: true)
    :persistent_term.put(@bytes_key, counter)

    {:ok, %{inflight: %{}}}
  end

  @impl GenServer
  def handle_call({:singleflight_dir, key, loader, ttl_ms}, from, state) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@dir_table, key) do
      [{^key, files, truncated?, expires_at}] when expires_at > now ->
        {:reply, {:ok, files, truncated?}, state}

      _ ->
        case Map.get(state.inflight, key) do
          nil ->
            parent = self()

            {:ok, pid} =
              Task.Supervisor.start_child(AB.Tools.TaskSupervisor, fn ->
                result =
                  try do
                    loader.()
                  rescue
                    e -> {:error, {:loader_exception, Exception.message(e)}}
                  catch
                    kind, reason -> {:error, {:loader_exit, {kind, reason}}}
                  end

                send(parent, {:singleflight_done, key, ttl_ms, result})
              end)

            ref = Process.monitor(pid)
            inflight = Map.put(state.inflight, key, %{waiters: [from], ref: ref, pid: pid})
            {:noreply, %{state | inflight: inflight}}

          entry ->
            inflight = Map.put(state.inflight, key, %{entry | waiters: [from | entry.waiters]})
            {:noreply, %{state | inflight: inflight}}
        end
    end
  end

  @impl GenServer
  def handle_info({:singleflight_done, key, ttl_ms, result}, state) do
    case Map.pop(state.inflight, key) do
      {nil, _} ->
        {:noreply, state}

      {%{waiters: waiters, ref: ref}, inflight} ->
        Process.demonitor(ref, [:flush])

        case result do
          {:ok, files, truncated?} ->
            put_dir_entry(key, files, truncated?, System.monotonic_time(:millisecond) + ttl_ms)

          _ ->
            :ok
        end

        Enum.each(waiters, &GenServer.reply(&1, result))
        {:noreply, %{state | inflight: inflight}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.inflight, fn {_k, v} -> v.ref == ref end) do
      nil ->
        {:noreply, state}

      {key, %{waiters: waiters}} ->
        inflight = Map.delete(state.inflight, key)
        Enum.each(waiters, &GenServer.reply(&1, {:error, {:loader_down, reason}}))
        {:noreply, %{state | inflight: inflight}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp fetch_dir_singleflight(key, loader, ttl_ms) do
    if Process.whereis(__MODULE__) != nil and Process.whereis(AB.Tools.TaskSupervisor) != nil do
      try do
        GenServer.call(
          __MODULE__,
          {:singleflight_dir, key, loader, ttl_ms},
          @singleflight_timeout_ms
        )
      catch
        :exit, _ -> loader.()
      end
    else
      case loader.() do
        {:ok, files, truncated?} ->
          put_dir_entry(key, files, truncated?, System.monotonic_time(:millisecond) + ttl_ms)
          {:ok, files, truncated?}

        other ->
          other
      end
    end
  end

  defp put_dir_entry(key, files, truncated?, expires_at) do
    if :ets.info(@dir_table, :size) >= @dir_max_entries do
      :ets.delete_all_objects(@dir_table)
    end

    :ets.insert(@dir_table, {key, files, truncated?, expires_at})
  rescue
    ArgumentError -> :ok
  end

  defp table_ready? do
    :ets.whereis(@table) != :undefined
  end

  defp dir_table_ready? do
    :ets.whereis(@dir_table) != :undefined
  end

  defp maybe_put_key(key, mtime, size, value, expires_at) do
    val_bytes = byte_size(value)

    if val_bytes <= div(@max_bytes, 4) do
      if :ets.info(@table, :size) >= @max_entries or current_bytes() + val_bytes > @max_bytes do
        evict_to_budget(val_bytes)
      end

      old_bytes =
        case :ets.lookup(@table, key) do
          [{^key, _m, _s, old_v, _e}] when is_binary(old_v) -> byte_size(old_v)
          _ -> 0
        end

      :ets.insert(@table, {key, mtime, size, value, expires_at})
      add_bytes(val_bytes - old_bytes)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp delete_with_accounting(key) do
    case :ets.take(@table, key) do
      [{^key, _m, _s, v, _e}] when is_binary(v) -> add_bytes(-byte_size(v))
      _ -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp evict_to_budget(needed_bytes) do
    now = System.monotonic_time(:millisecond)

    # First pass: drop expired entries without wiping hot files.
    expired =
      :ets.select(@table, [
        {{:"$1", :_, :_, :"$2", :"$3"}, [{:<, :"$3", now}], [{{:"$1", :"$2"}}]}
      ])

    Enum.each(expired, fn {k, _v} -> delete_with_accounting(k) end)

    # If still over budget, clear cleanly to keep eviction O(1) amortized.
    if :ets.info(@table, :size) >= @max_entries or current_bytes() + needed_bytes > @max_bytes do
      :ets.delete_all_objects(@table)
      reset_bytes_counter()
    end
  rescue
    ArgumentError -> :ok
  end

  defp current_bytes do
    case :persistent_term.get(@bytes_key, nil) do
      nil -> 0
      ref -> max(:atomics.get(ref, 1), 0)
    end
  end

  defp add_bytes(delta) when is_integer(delta) do
    case :persistent_term.get(@bytes_key, nil) do
      nil -> :ok
      ref -> :atomics.add(ref, 1, delta)
    end
  end

  defp reset_bytes_counter do
    case :persistent_term.get(@bytes_key, nil) do
      nil -> :ok
      ref -> :atomics.put(ref, 1, 0)
    end
  end
end
