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
    launchers = Keyword.get(opts, :launchers, AB.Process.AdmissionLaunchers)
    children = Keyword.get(opts, :children, AB.Process.Children)
    stat_cwd = Keyword.get(opts, :stat_cwd, &stat_cwd/1)

    {:ok,
     %{
       table: table,
       queue_counter: queue_counter,
       in_flight: %{},
       monitors: %{},
       max_in_flight: max_in_flight,
       tasks: tasks,
       launchers: launchers,
       children: children,
       stat_cwd: stat_cwd
     }}
  end

  @impl true
  def handle_call(
        {:start_admission, caller, token, session, deadline, opts},
        from,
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
        ref = make_ref()
        owner = self()
        tasks = state.tasks
        children = state.children

        # Launch Task.Supervisor.start_child/2 asynchronously under a dedicated
        # launcher supervisor so a stalled AB.Process.Tasks never blocks
        # Admissions from enforcing deadlines on starters it already owns.
        case start_launcher_task(state.launchers, fn ->
               result =
                 start_starter_task(
                   tasks,
                   caller,
                   token,
                   session,
                   deadline,
                   children,
                   cwd,
                   stat_fn
                 )

               send(owner, {:launcher_result, ref, result})
             end) do
          {:ok, launcher_pid} ->
            launcher_ref = Process.monitor(launcher_pid)
            remaining = max(deadline - System.monotonic_time(:millisecond), 0)
            timer = Process.send_after(self(), {:starter_timeout, ref}, remaining)

            entry = %{
              from: from,
              launcher_pid: launcher_pid,
              launcher_ref: launcher_ref,
              pid: nil,
              task_ref: nil,
              token: token,
              timer: timer
            }

            {:noreply,
             %{
               state
               | in_flight: Map.put(in_flight, ref, entry),
                 monitors: Map.put(state.monitors, launcher_ref, {:launcher, ref})
             }}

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
  def handle_info({:launcher_result, ref, {:ok, starter_pid}}, state) do
    case Map.get(state.in_flight, ref) do
      %{from: from, launcher_ref: lref} = entry when not is_nil(from) ->
        Process.demonitor(lref, [:flush])
        task_ref = Process.monitor(starter_pid)
        GenServer.reply(from, {:ok, starter_pid})

        updated = %{
          entry
          | from: nil,
            launcher_pid: nil,
            launcher_ref: nil,
            pid: starter_pid,
            task_ref: task_ref
        }

        monitors =
          state.monitors
          |> Map.delete(lref)
          |> Map.put(task_ref, {:starter, ref})

        {:noreply,
         %{state | in_flight: Map.put(state.in_flight, ref, updated), monitors: monitors}}

      _ ->
        Process.exit(starter_pid, :kill)
        {:noreply, state}
    end
  end

  def handle_info({:launcher_result, ref, {:error, reason}}, state) do
    case Map.pop(state.in_flight, ref) do
      {%{from: from} = entry, in_flight} ->
        state = cleanup_entry(state, entry, in_flight)

        if from do
          reply =
            if reason == :max_children, do: {:error, :overloaded}, else: {:error, :unavailable}

          GenServer.reply(from, reply)
        end

        {:noreply, state}

      {nil, _in_flight} ->
        {:noreply, state}
    end
  end

  def handle_info({:starter_timeout, ref}, state) do
    case Map.get(state.in_flight, ref) do
      %{pid: pid, launcher_pid: lpid, from: from, token: token} = entry ->
        cancel(token)
        if from, do: GenServer.reply(from, {:error, :admission_timeout})
        if is_pid(lpid), do: Process.exit(lpid, :kill)
        if is_pid(pid), do: Process.exit(pid, :kill)

        if is_pid(pid) do
          {:noreply, %{state | in_flight: Map.put(state.in_flight, ref, %{entry | from: nil})}}
        else
          {_, in_flight} = Map.pop(state.in_flight, ref)
          {:noreply, cleanup_entry(state, entry, in_flight)}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon_ref) do
      {{:launcher, ref}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.pop(state.in_flight, ref) do
          {%{from: from} = entry, in_flight} ->
            if from, do: GenServer.reply(from, {:error, :unavailable})
            {:noreply, cleanup_entry(state, %{entry | launcher_ref: nil}, in_flight)}

          {nil, _in_flight} ->
            {:noreply, state}
        end

      {{:starter, ref}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.pop(state.in_flight, ref) do
          {entry, in_flight} when not is_nil(entry) ->
            {:noreply, cleanup_entry(state, %{entry | task_ref: nil}, in_flight)}

          {nil, _in_flight} ->
            {:noreply, state}
        end

      {nil, _monitors} ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp cleanup_entry(state, entry, in_flight) do
    _ = Process.cancel_timer(entry.timer, async: true, info: false)
    :ets.delete(state.table, entry.token)

    monitors =
      state.monitors
      |> maybe_demonitor(entry.launcher_ref)
      |> maybe_demonitor(entry.task_ref)

    %{state | in_flight: in_flight, monitors: monitors}
  end

  defp maybe_demonitor(monitors, nil), do: monitors

  defp maybe_demonitor(monitors, ref) do
    Process.demonitor(ref, [:flush])
    Map.delete(monitors, ref)
  end

  defp start_launcher_task(launchers, fun) do
    Task.Supervisor.start_child(launchers, fn ->
      Process.flag(:max_heap_size, %{size: 500_000, kill: true, error_logger: false})
      Process.set_label(:ab_process_admit_launcher)
      fun.()
    end)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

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
