defmodule AB.Process.Admissions do
  @moduledoc false
  use GenServer

  alias AB.Platform.Retry
  alias AB.Process.Worker

  @table __MODULE__
  @queue_counter_key :pending_calls
  @max_in_flight 32
  @max_queue_len 64
  @max_heap_size 2_000_000

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  def start_admission(
        caller,
        token,
        session,
        deadline,
        call_timeout,
        server \\ __MODULE__,
        opts \\ []
      )
      when is_pid(caller) and is_reference(token) and is_integer(deadline) and
             is_integer(call_timeout) and call_timeout >= 0 and is_list(opts) do
    request = {:start_admission, caller, token, session, deadline, opts}

    with pid when is_pid(pid) and pid != self() <- resolve_server(server),
         {:ok, counter} <- queue_counter(pid),
         :ok <- claim_queue_slot(counter) do
      # A kill between claiming the slot and sending the request can strand
      # the slot until Admissions restarts. Once sent, the request owns it.
      GenServer.call(pid, request, call_timeout)
    else
      :overloaded -> {:error, :overloaded}
      _ -> {:error, :unavailable}
    end
  catch
    :exit, {:timeout, _} -> {:error, :admission_timeout}
    :exit, _reason -> {:error, :unavailable}
  end

  def claim(token) when is_reference(token) do
    :ets.update_counter(@table, token, {2, 1}) == 1
  catch
    :error, :badarg -> false
  end

  def cancel(token) when is_reference(token) do
    _ = :ets.update_counter(@table, token, {2, 100})
    :ok
  catch
    :error, :badarg -> :ok
  end

  def cancelled?(token) when is_reference(token) do
    case :ets.lookup(@table, token) do
      [{^token, state}] when state < 100 -> false
      _ -> true
    end
  catch
    :error, :badarg -> true
  end

  @impl true
  def init(opts) do
    Process.flag(:message_queue_data, :off_heap)
    Process.flag(:max_heap_size, %{size: @max_heap_size, kill: true, error_logger: false})
    Process.set_label(:ab_process_admissions)

    table =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    queue_counter = :atomics.new(1, signed: true)
    :ets.insert(table, {@queue_counter_key, self(), queue_counter})

    max_in_flight = Keyword.get(opts, :max_in_flight, @max_in_flight)
    tasks = Keyword.get(opts, :tasks, AB.Process.Tasks)
    children = Keyword.get(opts, :children, AB.Process.Children)
    stat_cwd = Keyword.get(opts, :stat_cwd, &stat_cwd/1)

    {:ok,
     %{
       table: table,
       queue_counter: queue_counter,
       in_flight: %{},
       max_in_flight: max_in_flight,
       tasks: tasks,
       children: children,
       stat_cwd: stat_cwd
     }}
  end

  @impl true
  def handle_call(
        {:start_admission, caller, token, session, deadline, opts},
        _from,
        %{in_flight: in_flight, max_in_flight: max_in_flight} = state
      ) do
    :atomics.sub(state.queue_counter, 1, 1)
    now = System.monotonic_time(:millisecond)

    cond do
      now > deadline or not Process.alive?(caller) ->
        {:reply, {:error, :admission_timeout}, state}

      overloaded?(in_flight, state.children, max_in_flight) ->
        {:reply, {:error, :overloaded}, state}

      true ->
        :ets.insert(state.table, {token, 0})
        cwd = Keyword.get(opts, :cwd)
        stat_fn = Keyword.get(opts, :stat_cwd, state.stat_cwd)

        case start_starter_task(
               state.tasks,
               caller,
               token,
               session,
               deadline,
               state.children,
               cwd,
               stat_fn
             ) do
          {:ok, pid} ->
            ref = Process.monitor(pid)
            remaining = max(deadline - System.monotonic_time(:millisecond), 0)
            timer = Process.send_after(self(), {:starter_timeout, ref}, remaining)
            in_flight = Map.put(in_flight, ref, {pid, token, timer})
            {:reply, {:ok, pid}, %{state | in_flight: in_flight}}

          {:error, :max_children} ->
            :ets.delete(state.table, token)
            {:reply, {:error, :overloaded}, state}

          {:error, _reason} ->
            :ets.delete(state.table, token)
            {:reply, {:error, :unavailable}, state}
        end
    end
  end

  @impl true
  def handle_info({:starter_timeout, ref}, state) do
    case Map.get(state.in_flight, ref) do
      {pid, token, _timer} ->
        cancel(token)
        Process.exit(pid, :kill)
        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.in_flight, ref) do
      {{_pid, token, timer}, in_flight} ->
        _ = Process.cancel_timer(timer, async: true, info: false)
        :ets.delete(state.table, token)
        {:noreply, %{state | in_flight: in_flight}}

      {nil, _in_flight} ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp resolve_server(pid) when is_pid(pid), do: pid
  defp resolve_server(name) when is_atom(name), do: Process.whereis(name)
  defp resolve_server(other), do: GenServer.whereis(other)

  defp queue_counter(pid) do
    # A caller can resolve the old PID just before Admissions restarts.
    case :ets.lookup(@table, @queue_counter_key) do
      [{@queue_counter_key, ^pid, counter}] -> {:ok, counter}
      _ -> :error
    end
  catch
    :error, :badarg -> :error
  end

  defp claim_queue_slot(counter) do
    claim_queue_slot(counter, :atomics.get(counter, 1))
  end

  defp claim_queue_slot(_counter, current) when current >= @max_queue_len do
    :overloaded
  end

  defp claim_queue_slot(counter, current) do
    case :atomics.compare_exchange(counter, 1, current, current + 1) do
      :ok -> :ok
      actual -> claim_queue_slot(counter, actual)
    end
  end

  defp overloaded?(in_flight, children, max_in_flight) do
    map_size(in_flight) >= max_in_flight or children_overloaded?(children, max_in_flight)
  end

  defp children_overloaded?(children, max_in_flight) do
    case resolve_server(children) do
      pid when is_pid(pid) ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, len} -> len >= max_in_flight
          nil -> false
        end

      nil ->
        false
    end
  end

  defp start_starter_task(tasks, caller, token, session, deadline, children, cwd, stat_cwd) do
    Task.Supervisor.start_child(tasks, fn ->
      run_starter(caller, token, session, deadline, children, cwd, stat_cwd)
    end)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp run_starter(caller, token, session, deadline, children, cwd, stat_cwd) do
    Process.flag(:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false})
    Process.set_label(:ab_process_admit)

    if expired?(caller, token, deadline) do
      :ok
    else
      result = start_admitted_worker(caller, token, session, deadline, children, cwd, stat_cwd)

      case result do
        {:ok, job} ->
          if expired?(caller, token, deadline) do
            send(job, {:abort_admission, token})
          else
            send(caller, {token, {:ok, job}})
          end

        other ->
          if not cancelled?(token) and Process.alive?(caller) do
            send(caller, {token, other})
          end
      end
    end
  end

  defp start_admitted_worker(caller, token, session, deadline, children, cwd, stat_cwd) do
    case validate_cwd_fs(cwd, stat_cwd) do
      :ok ->
        if expired?(caller, token, deadline) do
          {:error, :admission_timeout}
        else
          try do
            DynamicSupervisor.start_child(
              children,
              {Worker, {caller, token, session, deadline}}
            )
          catch
            :exit, _reason -> {:error, :unavailable}
          end
        end

      {:error, :invalid_cwd} ->
        {:error, :invalid_cwd}
    end
  end

  defp validate_cwd_fs(nil, _stat_fun), do: :ok

  defp validate_cwd_fs(cwd, stat_fun) when is_binary(cwd) do
    case stat_fun.(cwd) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      _ -> {:error, :invalid_cwd}
    end
  end

  defp stat_cwd(path) do
    if AB.Platform.os_family() == :windows do
      Retry.run(
        fn -> raw_stat(path) end,
        [:eacces, :ebusy],
        4,
        10,
        &:timer.sleep/1,
        fn _, _, _ -> :ok end
      )
    else
      raw_stat(path)
    end
  end

  # Bypass OTP's shared file_server_2 so a stalled mount only blocks this bounded starter.
  defp raw_stat(path) do
    case :file.read_file_info(path, [:raw]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info)}
      {:error, _} = error -> error
    end
  end

  defp expired?(caller, token, deadline) do
    cond do
      System.monotonic_time(:millisecond) > deadline -> true
      cancelled?(token) -> true
      not Process.alive?(caller) -> true
      true -> false
    end
  end
end
