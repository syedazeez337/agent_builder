defmodule AB.Tools.Native.PathLock do
  @moduledoc """
  Supervised per-path serialization lock for BEAM-local file edits.

  Serializes concurrent `edit_file` calls targeting the same canonical path so
  two edits cannot verify the same snapshot concurrently and overwrite each
  other while the lock server stays alive. Monitors lock holders and queued
  waiters so crashed callers release their locks immediately (W1), and
  withdraws timed-out acquire requests synchronously so expired callers can
  never strand a lock. Waiter queues per path are bounded to prevent unbounded
  memory growth (W8).
  """

  use GenServer

  alias AB.Observe.{Clock, Label}
  alias AB.Platform

  @max_heap_words 2_000_000
  @max_waiters_per_path 64
  @release_timeout_ms 2_000

  @typedoc "Server reference for `AB.Tools.Native.PathLock`."
  @type server :: GenServer.server()

  @doc "Starts the supervised per-path lock server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, _opts} = Keyword.pop(opts, :name, __MODULE__)

    gen_opts =
      [spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]] ++
        if(name, do: [name: name], else: [])

    GenServer.start_link(__MODULE__, :ok, gen_opts)
  end

  @doc """
  Acquires the per-path lock for `canonical_path` within `deadline`, executes
  `fun`, and releases the lock in an `after` block.
  """
  @spec with_lock(String.t(), integer(), Clock.t(), (-> result), server()) ::
          result | {:error, :timeout | :overloaded | :unavailable}
        when result: var
  def with_lock(canonical_path, deadline, clock, fun, server \\ __MODULE__)
      when is_binary(canonical_path) and is_integer(deadline) and is_function(fun, 0) do
    key = lock_key(canonical_path)
    remaining = Clock.remaining(clock, deadline)

    if remaining == 0 do
      {:error, :timeout}
    else
      case acquire(server, key, remaining) do
        {:ok, token} ->
          try do
            fun.()
          after
            release(server, key, token)
          end

        {:error, _reason} = error ->
          error
      end
    end
  end

  @impl GenServer
  def init(:ok) do
    Label.set(:tools_path_lock)
    {:ok, %{locks: %{}, monitors: %{}}}
  end

  @impl GenServer
  def handle_call({:acquire, key, req_id}, {caller_pid, _tag} = from, state) do
    case Map.get(state.locks, key) do
      nil ->
        token = make_ref()
        mon_ref = Process.monitor(caller_pid)

        entry = %{
          owner: caller_pid,
          token: token,
          req_id: req_id,
          mon_ref: mon_ref,
          waiters: :queue.new()
        }

        state = put_in(state.locks[key], entry)
        state = put_in(state.monitors[mon_ref], {:owner, key, token})
        {:reply, {:ok, token}, state}

      %{waiters: waiters} = entry ->
        if :queue.len(waiters) >= @max_waiters_per_path do
          {:reply, {:error, :overloaded}, state}
        else
          waiter_ref = Process.monitor(caller_pid)
          new_waiters = :queue.in({from, caller_pid, waiter_ref, req_id}, waiters)
          state = put_in(state.locks[key], %{entry | waiters: new_waiters})
          state = put_in(state.monitors[waiter_ref], {:waiter, key, from})
          {:noreply, state}
        end
    end
  end

  def handle_call({:release, key, token}, _from, state) do
    {:reply, :ok, release_owner(state, key, token)}
  end

  def handle_call({:cancel, key, req_id}, _from, state) do
    {:reply, :ok, cancel_request(state, key, req_id)}
  end

  @impl GenServer
  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon_ref) do
      {nil, state} ->
        {:noreply, state}

      {{:owner, key, token}, state} ->
        {:noreply, release_owner(state, key, token)}

      {{:waiter, key, from}, state} ->
        {:noreply, remove_waiter_by_from(state, key, from)}
    end
  end

  defp acquire(server, key, timeout) do
    req_id = make_ref()

    try do
      GenServer.call(server, {:acquire, key, req_id}, timeout)
    catch
      :exit, {:timeout, _} ->
        cancel(server, key, req_id)
        {:error, :timeout}

      :exit, _reason ->
        {:error, :unavailable}
    end
  end

  defp release(server, key, token) do
    GenServer.call(server, {:release, key, token}, @release_timeout_ms)
  catch
    :exit, _reason -> :ok
  end

  defp cancel(server, key, req_id) do
    GenServer.call(server, {:cancel, key, req_id}, @release_timeout_ms)
  catch
    :exit, _reason -> :ok
  end

  defp cancel_request(state, key, req_id) do
    case Map.get(state.locks, key) do
      nil ->
        state

      %{req_id: ^req_id, token: token} ->
        # The request was granted right as the caller timed out; release it now.
        release_owner(state, key, token)

      %{waiters: waiters} = entry ->
        {remaining, dropped_refs} =
          waiters
          |> :queue.to_list()
          |> Enum.reduce({[], []}, fn
            {_from, _pid, waiter_ref, ^req_id}, {keep, refs} ->
              {keep, [waiter_ref | refs]}

            waiter, {keep, refs} ->
              {[waiter | keep], refs}
          end)

        state =
          Enum.reduce(dropped_refs, state, fn ref, acc ->
            Process.demonitor(ref, [:flush])
            %{acc | monitors: Map.delete(acc.monitors, ref)}
          end)

        put_in(state.locks[key], %{entry | waiters: :queue.from_list(Enum.reverse(remaining))})
    end
  end

  defp release_owner(state, key, token) do
    case Map.get(state.locks, key) do
      %{token: ^token, mon_ref: mon_ref, waiters: waiters} ->
        Process.demonitor(mon_ref, [:flush])
        state = %{state | monitors: Map.delete(state.monitors, mon_ref)}
        grant_next(state, key, waiters)

      _other ->
        state
    end
  end

  defp grant_next(state, key, waiters) do
    case :queue.out(waiters) do
      {:empty, _q} ->
        %{state | locks: Map.delete(state.locks, key)}

      {{:value, {from, waiter_pid, waiter_ref, req_id}}, rest} ->
        state = %{state | monitors: Map.delete(state.monitors, waiter_ref)}

        if Process.alive?(waiter_pid) do
          token = make_ref()

          entry = %{
            owner: waiter_pid,
            token: token,
            req_id: req_id,
            mon_ref: waiter_ref,
            waiters: rest
          }

          state = put_in(state.locks[key], entry)
          state = put_in(state.monitors[waiter_ref], {:owner, key, token})
          GenServer.reply(from, {:ok, token})
          state
        else
          Process.demonitor(waiter_ref, [:flush])
          grant_next(state, key, rest)
        end
    end
  end

  defp remove_waiter_by_from(state, key, target_from) do
    case Map.get(state.locks, key) do
      nil ->
        state

      %{waiters: waiters} = entry ->
        filtered =
          waiters
          |> :queue.to_list()
          |> Enum.reject(fn {from, _pid, _ref, _req_id} -> from == target_from end)
          |> :queue.from_list()

        put_in(state.locks[key], %{entry | waiters: filtered})
    end
  end

  defp lock_key(canonical_path) do
    if Platform.case_sensitive_paths?() do
      canonical_path
    else
      :string.casefold(canonical_path)
    end
  end
end
