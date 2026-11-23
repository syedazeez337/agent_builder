defmodule AB.Data.BlobStore.TmpTracker do
  @moduledoc false

  use GenServer

  @table :ab_data_active_tmp_files

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  # Called from AB.Data.Application.init/1 so the ETS table is owned by
  # AB.Data.Supervisor and survives TmpTracker crashes and restarts.
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    :ok
  end

  @spec register(Path.t(), reference() | nil) :: :ok
  def register(path, token \\ nil) when is_binary(path) do
    if :ets.whereis(@table) != :undefined do
      key = normalize_key(path)
      pid = self()
      :ets.insert(@table, {key, pid, token})
      cast_safe({:watch, pid, key})
    end

    :ok
  end

  @spec unregister(Path.t()) :: :ok
  def unregister(path) when is_binary(path) do
    if :ets.whereis(@table) != :undefined do
      key = normalize_key(path)
      pid = self()
      :ets.match_delete(@table, {key, pid, :_})
      cast_safe({:unwatch, pid, key})
    end

    :ok
  end

  @spec unregister_token(reference()) :: :ok
  def unregister_token(token) when is_reference(token) do
    if :ets.whereis(@table) != :undefined do
      pid = self()
      paths = :ets.match(@table, {:"$1", pid, token})
      :ets.match_delete(@table, {:_, pid, token})

      for [path] <- paths do
        cast_safe({:unwatch, pid, path})
      end
    end

    :ok
  end

  @spec active?(Path.t()) :: boolean()
  def active?(path) when is_binary(path) do
    key = normalize_key(path)

    case :ets.whereis(@table) do
      :undefined ->
        false

      _ref ->
        case :ets.lookup(@table, key) do
          [{^key, pid, _token} = entry] when is_pid(pid) ->
            if Process.alive?(pid) do
              true
            else
              :ets.delete_object(@table, entry)
              false
            end

          _other ->
            false
        end
    end
  end

  @impl GenServer
  def init(:ok) do
    Process.set_label({AB.Data.BlobStore, :tmp_tracker})
    Process.flag(:message_queue_data, :off_heap)
    :ok = ensure_table()
    {:ok, rebuild_monitors()}
  end

  @impl GenServer
  def handle_cast({:watch, pid, path}, state) do
    if Process.alive?(pid) do
      {:noreply, track_pid_path(state, pid, path)}
    else
      :ets.match_delete(@table, {:_, pid, :_})
      {:noreply, state}
    end
  end

  def handle_cast({:unwatch, pid, path}, state) do
    {:noreply, untrack_pid_path(state, pid, path)}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    if :ets.whereis(@table) != :undefined do
      :ets.match_delete(@table, {:_, pid, :_})
    end

    state = %{
      state
      | by_ref: Map.delete(state.by_ref, ref),
        by_pid: Map.delete(state.by_pid, pid)
    }

    {:noreply, state}
  end

  defp rebuild_monitors do
    initial = %{by_pid: %{}, by_ref: %{}}

    :ets.foldl(
      fn {path, pid, _token} = entry, acc ->
        if is_pid(pid) and Process.alive?(pid) do
          track_pid_path(acc, pid, path)
        else
          :ets.delete_object(@table, entry)
          acc
        end
      end,
      initial,
      @table
    )
  end

  defp track_pid_path(state, pid, path) do
    case Map.get(state.by_pid, pid) do
      {ref, paths} ->
        %{state | by_pid: Map.put(state.by_pid, pid, {ref, MapSet.put(paths, path)})}

      nil ->
        ref = Process.monitor(pid)

        %{
          state
          | by_pid: Map.put(state.by_pid, pid, {ref, MapSet.new([path])}),
            by_ref: Map.put(state.by_ref, ref, pid)
        }
    end
  end

  defp untrack_pid_path(state, pid, path) do
    case Map.get(state.by_pid, pid) do
      {ref, paths} ->
        remaining = MapSet.delete(paths, path)

        if MapSet.size(remaining) == 0 do
          Process.demonitor(ref, [:flush])

          %{
            state
            | by_pid: Map.delete(state.by_pid, pid),
              by_ref: Map.delete(state.by_ref, ref)
          }
        else
          %{state | by_pid: Map.put(state.by_pid, pid, {ref, remaining})}
        end

      nil ->
        state
    end
  end

  defp cast_safe(msg) do
    GenServer.cast(__MODULE__, msg)
  catch
    :exit, _reason -> :ok
  end

  defp normalize_key(path), do: String.replace(path, "\\", "/")
end
