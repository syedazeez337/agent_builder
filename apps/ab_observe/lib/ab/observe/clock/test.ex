defmodule AB.Observe.Clock.Test do
  @moduledoc """
  A manual clock for tests. Time moves only when the test calls `advance/2`
  or `jump/2`, so no test needs a real sleep.

      server = start_supervised!(AB.Observe.Clock.Test)
      clock = AB.Observe.Clock.Test.clock(server)
      {:ok, pid} = MyWorker.start_link(clock: clock)
      :ok = AB.Observe.Clock.Test.await_pending(clock, 1)
      :ok = AB.Observe.Clock.Test.advance(clock, 5_000)

  `advance/2` moves monotonic and system time forward together, then fires
  every timer and wakes every sleeper whose deadline has passed, in deadline
  order (ties in the order they were scheduled), before it returns.
  `jump/2` moves only system time, as a suspend, NTP correction or manual
  clock change would (weather W7). Timers follow monotonic time, so a jump
  never fires them.

  `await_pending/3` waits until code under test has scheduled a timer or
  started a sleep, which removes the race between the test advancing the
  clock and the code reaching its wait.

  A caller blocked in `sleep/2` gives up after 30 s of real time if the
  test never advances the clock, so a broken test fails instead of hanging.
  """

  use GenServer

  @behaviour AB.Observe.Clock

  @call_timeout 5_000
  @sleep_timeout 30_000
  @default_system_ms 1_767_225_600_000

  @type server :: GenServer.server()
  @type clock_or_server :: AB.Observe.Clock.t() | server()
  @type option ::
          {:monotonic_ms, integer()} | {:system_ms, integer()} | {:name, GenServer.name()}

  @doc """
  Starts a test clock.

  Options: `:monotonic_ms` (default 0), `:system_ms` (default
  2026-01-01T00:00:00Z) and `:name`.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    opts = Keyword.validate!(opts, monotonic_ms: 0, system_ms: @default_system_ms)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Returns the clock value to pass to code under test."
  @spec clock(server()) :: AB.Observe.Clock.t()
  def clock(server), do: {__MODULE__, server}

  @doc """
  Moves monotonic and system time forward by `ms` and fires everything that
  became due. Returns after all due messages are sent and sleepers woken.
  """
  @spec advance(clock_or_server(), non_neg_integer()) :: :ok
  def advance(clock, ms) when is_integer(ms) and ms >= 0,
    do: GenServer.call(server(clock), {:advance, ms}, @call_timeout)

  @doc """
  Moves system time by `ms` (negative moves it back) without touching
  monotonic time or timers.
  """
  @spec jump(clock_or_server(), integer()) :: :ok
  def jump(clock, ms) when is_integer(ms),
    do: GenServer.call(server(clock), {:jump, ms}, @call_timeout)

  @doc "Returns the number of pending timers and sleepers."
  @spec pending(clock_or_server()) :: non_neg_integer()
  def pending(clock), do: GenServer.call(server(clock), :pending, @call_timeout)

  @doc """
  Waits up to `timeout` ms of real time until at least `count` timers or
  sleepers are pending. Returns `{:error, :timeout}` if they never appear.
  """
  @spec await_pending(clock_or_server(), pos_integer(), non_neg_integer()) ::
          :ok | {:error, :timeout}
  def await_pending(clock, count, timeout \\ 1_000)
      when is_integer(count) and count > 0 and is_integer(timeout) and timeout >= 0 do
    waiting_call(server(clock), {:await_pending, count}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @impl AB.Observe.Clock
  @doc "Returns the current monotonic time of the test clock."
  @spec monotonic_time(server(), System.time_unit()) :: integer()
  def monotonic_time(server, unit) do
    {monotonic, _system} = GenServer.call(server, :now, @call_timeout)
    System.convert_time_unit(monotonic, :millisecond, unit)
  end

  @impl AB.Observe.Clock
  @doc "Returns the current system time of the test clock."
  @spec system_time(server(), System.time_unit()) :: integer()
  def system_time(server, unit) do
    {_monotonic, system} = GenServer.call(server, :now, @call_timeout)
    System.convert_time_unit(system, :millisecond, unit)
  end

  @impl AB.Observe.Clock
  @doc "Blocks until the test advances the clock by `ms`."
  @spec sleep(server(), non_neg_integer()) :: :ok
  def sleep(_server, 0), do: :ok

  def sleep(server, ms) when is_integer(ms) and ms > 0,
    do: waiting_call(server, {:sleep, ms}, @sleep_timeout)

  @impl AB.Observe.Clock
  @doc "Schedules `message` for `dest` when the clock reaches now plus `ms`."
  @spec send_after(server(), AB.Observe.Clock.dest(), term(), non_neg_integer()) :: reference()
  def send_after(server, dest, message, ms)
      when (is_pid(dest) or is_atom(dest)) and is_integer(ms) and ms >= 0,
      do: GenServer.call(server, {:send_after, dest, message, ms}, @call_timeout)

  @impl AB.Observe.Clock
  @doc "Cancels a pending timer, returning the milliseconds that were left."
  @spec cancel_timer(server(), reference()) :: non_neg_integer() | false
  def cancel_timer(server, ref), do: GenServer.call(server, {:cancel, ref}, @call_timeout)

  @impl GenServer
  def init(opts) do
    AB.Observe.Label.set(:test_clock)

    {:ok,
     %{
       monotonic: opts[:monotonic_ms],
       offset: opts[:system_ms] - opts[:monotonic_ms],
       entries: %{},
       seq: 0,
       waiters: %{}
     }}
  end

  @impl GenServer
  def handle_call(:now, _from, state),
    do: {:reply, {state.monotonic, state.monotonic + state.offset}, state}

  def handle_call(:pending, _from, state), do: {:reply, pending_count(state), state}

  def handle_call({:advance, ms}, _from, state) do
    state = %{state | monotonic: state.monotonic + ms}

    {due, rest} =
      Map.split_with(state.entries, fn {_ref, entry} -> entry.deadline <= state.monotonic end)

    due
    |> Enum.sort_by(fn {_ref, entry} -> {entry.deadline, entry.seq} end)
    |> Enum.each(fn {_ref, entry} -> fire(entry.action) end)

    {:reply, :ok, %{state | entries: rest}}
  end

  def handle_call({:jump, ms}, _from, state),
    do: {:reply, :ok, %{state | offset: state.offset + ms}}

  def handle_call({ref, {:sleep, ms}}, from, state) do
    monitor = monitor_caller(ref, from)
    {:noreply, schedule(state, ref, ms, {:wake, from, monitor})}
  end

  def handle_call({:send_after, dest, message, 0}, _from, state) do
    fire({:send, dest, message})
    {:reply, make_ref(), state}
  end

  def handle_call({:send_after, dest, message, ms}, _from, state) do
    ref = make_ref()
    {:reply, ref, schedule(state, ref, ms, {:send, dest, message})}
  end

  def handle_call({:cancel, ref}, _from, state) do
    case Map.pop(state.entries, ref) do
      {%{deadline: deadline, action: {:send, _, _}}, entries} ->
        {:reply, deadline - state.monotonic, %{state | entries: entries}}

      _ ->
        {:reply, false, state}
    end
  end

  def handle_call({ref, {:await_pending, count}}, from, state) do
    if pending_count(state) >= count do
      {:reply, :ok, state}
    else
      monitor = monitor_caller(ref, from)
      {:noreply, put_in(state.waiters[ref], {count, from, monitor})}
    end
  end

  @impl GenServer
  def handle_cast({:cancel_wait, ref}, state), do: {:noreply, drop_wait(state, ref)}

  @impl GenServer
  def handle_info({{:caller_down, ref}, _monitor, :process, _pid, _reason}, state),
    do: {:noreply, drop_wait(state, ref)}

  def handle_info(_message, state), do: {:noreply, state}

  defp waiting_call(server, request, timeout) do
    ref = make_ref()

    try do
      GenServer.call(server, {ref, request}, timeout)
    catch
      :exit, {:timeout, _} = reason ->
        # Calls and their cancellations from the same caller arrive in order.
        GenServer.cast(server, {:cancel_wait, ref})
        exit(reason)
    end
  end

  defp monitor_caller(ref, {pid, _tag}),
    do: :erlang.monitor(:process, pid, tag: {:caller_down, ref})

  defp drop_wait(state, ref) do
    case state.entries do
      %{^ref => %{action: {:wake, _from, monitor}}} ->
        Process.demonitor(monitor, [:flush])
        %{state | entries: Map.delete(state.entries, ref)}

      _ ->
        case Map.pop(state.waiters, ref) do
          {nil, _} ->
            state

          {{_count, _from, monitor}, waiters} ->
            Process.demonitor(monitor, [:flush])
            %{state | waiters: waiters}
        end
    end
  end

  # A caller may already be known dead to the test while its DOWN is in flight.
  defp pending_count(state) do
    Enum.count(state.entries, fn
      {_ref, %{action: {:wake, {pid, _tag}, _monitor}}} when node(pid) == node() ->
        Process.alive?(pid)

      _ ->
        true
    end)
  end

  defp schedule(state, ref, ms, action) do
    entry = %{deadline: state.monotonic + ms, seq: state.seq, action: action}
    state = %{state | entries: Map.put(state.entries, ref, entry), seq: state.seq + 1}
    notify_waiters(state)
  end

  defp notify_waiters(%{waiters: waiters} = state) when map_size(waiters) == 0, do: state

  defp notify_waiters(state) do
    pending = pending_count(state)

    {ready, waiting} =
      Map.split_with(state.waiters, fn {_ref, {count, _from, _monitor}} -> pending >= count end)

    Enum.each(ready, fn {_ref, {_count, from, monitor}} -> reply_and_demonitor(from, monitor) end)
    %{state | waiters: waiting}
  end

  defp reply_and_demonitor(from, monitor) do
    Process.demonitor(monitor, [:flush])
    GenServer.reply(from, :ok)
  end

  defp fire({:wake, from, monitor}), do: reply_and_demonitor(from, monitor)
  defp fire({:send, pid, message}) when is_pid(pid), do: send(pid, message)

  # An unregistered name drops the message, as erlang:send_after/3 does.
  defp fire({:send, name, message}) when is_atom(name) do
    case Process.whereis(name) do
      nil -> :ok
      pid -> send(pid, message)
    end
  end

  defp server({__MODULE__, server}), do: server
  defp server(server), do: server
end
