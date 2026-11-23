defmodule AB.Graph.StartRequests do
  @moduledoc false

  # Task.Supervisor's public start functions use infinite calls. Keep requests
  # asynchronous and retain their slots until the supervisor replies or dies.
  # The broker lives independently of individual runners and callers.
  use GenServer

  alias AB.Graph.QueueSlots

  @sweep_interval 1_000
  @max_heap_words 8_388_608

  def start_link(_opts),
    do: GenServer.start_link(__MODULE__, [], name: __MODULE__, timeout: 5_000)

  def enqueue(server, limit, tag, deadline, owner, fun) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() ->
        QueueSlots.enqueue(__MODULE__, pid, limit, {self(), tag, deadline, owner, fun})

      _ ->
        {:error, :runner_unavailable}
    end
  rescue
    ArgumentError -> {:error, :runner_unavailable}
    UndefinedFunctionError -> {:error, :runner_unavailable}
  end

  # A stale start can reach the supervisor after a suspension. Skip it before
  # starting a process, even if the broker no longer exists to receive its reply.
  def start_job(runner, owner, deadline, fun) do
    cond do
      System.monotonic_time(:millisecond) >= deadline -> :ignore
      Process.alive?(runner) and Process.alive?(owner) -> Task.start_link(fun)
      true -> {:error, :runner_unavailable}
    end
  end

  @impl GenServer
  def init([]) do
    Process.set_label(__MODULE__)
    Process.flag(:message_queue_data, :off_heap)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      include_shared_binaries: true
    })

    table = :ets.new(__MODULE__, [:named_table, :public, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_interval)
    {:ok, {table, :gen_server.reqids_new()}}
  end

  @impl GenServer
  def handle_info({:slot_ready, key, ticket}, {table, requests}) do
    requests =
      case :ets.lookup(table, key) do
        [{^key, ^ticket, {:waiting, start}}] -> dispatch(table, key, ticket, start, requests)
        _ -> requests
      end

    {:noreply, {table, requests}}
  end

  def handle_info(:sweep, {table, requests}) do
    requests =
      Enum.reduce(QueueSlots.waiting(table), requests, fn {key, ticket, {:waiting, start}},
                                                          pending ->
        dispatch(table, key, ticket, start, pending)
      end)

    Process.send_after(self(), :sweep, @sweep_interval)
    {:noreply, {table, requests}}
  end

  def handle_info(message, {table, requests} = state) do
    case :gen_server.check_response(message, requests, true) do
      {reply, {key, runner, tag}, rest} ->
        :ets.delete(table, key)
        deliver(runner, tag, reply)
        {:noreply, {table, rest}}

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch(
         table,
         {supervisor, _index} = key,
         ticket,
         {runner, tag, deadline, owner, fun},
         requests
       ) do
    if Process.alive?(runner) and System.monotonic_time(:millisecond) < deadline do
      :ets.insert(table, {key, ticket, :in_flight})

      # Task.Supervisor is a DynamicSupervisor. This request shape matches
      # DynamicSupervisor.start_child/2 on the pinned Elixir toolchain.
      mfa = {__MODULE__, :start_job, [runner, owner, deadline, fun]}
      child = {mfa, :temporary, :brutal_kill, :worker, [Task]}
      :gen_server.send_request(supervisor, {:start_child, child}, {key, runner, tag}, requests)
    else
      :ets.delete(table, key)
      deliver(runner, tag, {:reply, :ignore})
      requests
    end
  end

  defp deliver(runner, tag, {:reply, {:ok, pid}}) do
    if Process.alive?(runner) do
      send(runner, {:child_started, tag, {:ok, pid}})
    else
      Process.exit(pid, :kill)
    end
  end

  defp deliver(runner, tag, {:reply, :ignore}) do
    send(runner, {:child_started, tag, {:error, :timeout}})
  end

  defp deliver(runner, tag, _other) do
    send(runner, {:child_started, tag, {:error, :runner_unavailable}})
  end
end
