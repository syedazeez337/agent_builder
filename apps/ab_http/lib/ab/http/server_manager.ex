defmodule AB.HTTP.ServerManager do
  @moduledoc false

  use GenServer

  alias AB.HTTP.Plug.Pipeline
  alias AB.HTTP.Server
  alias AB.HTTP.Server.Registrar
  alias AB.HTTP.StateKeeper
  alias AB.Observe.Fault
  alias AB.Observe.Label

  @call_timeout 10_000
  @default_init_timeout 5_000
  @recent_start_ttl_ms 5_000
  @initial_restore_delay_ms 25
  @max_restore_delay_ms 250
  @max_heap_words 8 * 1024 * 1024

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, timeout: @call_timeout)
  end

  @spec start_server(keyword()) ::
          DynamicSupervisor.on_start_child()
          | {:error,
             Server.validation_error()
             | :init_timeout
             | :already_starting
             | :restore_pending
             | :restarting
             | :server_unavailable
             | term()}
  def start_server(opts) do
    with {:ok, config} <- Server.validate_options(opts),
         {:ok, compiled_downstream} <- preflight_plug_init(config) do
      scrubbed = Server.scrub_for_storage(opts, config)
      namespace = {:server, config.id}

      managed_opts =
        scrubbed
        |> Keyword.put(:id, config.id)
        |> Keyword.put(:plug, {:compiled, compiled_downstream})
        |> Keyword.put(:runtime_table, StateKeeper.runtime_table())
        |> Keyword.put(:runtime_key_prefix, namespace)
        |> maybe_put_sessions_table(config, namespace)

      init_timeout = config.init_timeout || @default_init_timeout
      call_timeout = init_timeout + min(max(init_timeout, 250), 5_000)
      deadline_ms = System.monotonic_time(:millisecond) + call_timeout
      start_ref = make_ref()

      try do
        GenServer.call(
          __MODULE__,
          {:start_server, start_ref, config.id, managed_opts, init_timeout, deadline_ms},
          call_timeout
        )
      catch
        :exit, {:timeout, _} ->
          GenServer.cast(__MODULE__, {:cancel_start, start_ref})
          {:error, :init_timeout}

        :exit, _reason ->
          {:error, :server_unavailable}
      end
    end
  end

  @spec stop_server(pid() | Label.id()) :: :ok | {:error, :not_found}
  def stop_server(server_ref) do
    GenServer.call(__MODULE__, {:stop_server, server_ref}, @call_timeout)
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @impl GenServer
  def init([]) do
    Label.set(:http_server_manager, "default")
    Process.flag(:message_queue_data, :off_heap)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      error_logger: true
    })

    state = %{
      pending_starts: %{},
      pending_by_id: %{},
      pending_by_mon: %{},
      recent_starts: %{},
      pending_restores: %{}
    }

    {:ok, state, {:continue, :restore}}
  end

  @impl GenServer
  def handle_continue(:restore, state) do
    next_state =
      Enum.reduce(StateKeeper.list_servers(), state, fn {id, opts}, acc ->
        attempt_restore(acc, id, opts, @initial_restore_delay_ms)
      end)

    {:noreply, next_state}
  end

  @impl GenServer
  def handle_call(
        {:start_server, start_ref, id, managed_opts, init_timeout, deadline_ms},
        from,
        state
      ) do
    cond do
      System.monotonic_time(:millisecond) >= deadline_ms ->
        {:reply, {:error, :init_timeout}, state}

      Map.has_key?(state.pending_by_id, id) ->
        {:reply, {:error, :already_starting}, state}

      Map.has_key?(state.pending_restores, id) ->
        {:reply, {:error, :restore_pending}, state}

      true ->
        case StateKeeper.register_server(id, managed_opts) do
          :ok ->
            start_and_await(state, start_ref, id, managed_opts, init_timeout, from)

          {:error, :already_registered} ->
            case lookup_registered_server(id) do
              pid when is_pid(pid) -> {:reply, {:error, {:already_started, pid}}, state}
              nil -> {:reply, {:error, :restarting}, state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:stop_server, pid}, _from, state) when is_pid(pid) do
    id_lookup =
      case lookup_id_by_pid(pid) do
        {:ok, id} -> {:ok, id}
        :error -> find_pending_id_by_pid(state, pid)
      end

    state =
      case id_lookup do
        {:ok, id} ->
          state = cancel_pending_start_for_id(state, id, {:error, :stopped})
          state = cancel_restore_for_id(state, id)
          state = drop_recent_starts_for_id(state, id)
          StateKeeper.unregister_server(id)
          state

        :error ->
          state
      end

    result = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, pid)
    {:reply, result, state}
  end

  def handle_call({:stop_server, ref}, _from, state) do
    cond do
      Map.has_key?(state.pending_by_id, ref) ->
        {entry, state} = pop_pending_start(state, Map.fetch!(state.pending_by_id, ref))
        cleanup_await_task(entry)
        _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, entry.pid)
        StateKeeper.unregister_server(ref)
        maybe_reply(entry.from, {:error, :stopped})
        {:reply, :ok, state}

      true ->
        case resolve_stop_target(ref) do
          {:ok, pid, actual_id} ->
            state = cancel_pending_start_for_id(state, actual_id, {:error, :stopped})
            state = cancel_restore_for_id(state, actual_id)
            state = drop_recent_starts_for_id(state, actual_id)
            StateKeeper.unregister_server(actual_id)
            result = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, pid)
            {:reply, result, state}

          :error ->
            if Map.has_key?(state.pending_restores, ref) or StateKeeper.registered?(ref) do
              state = cancel_restore_for_id(state, ref)
              state = drop_recent_starts_for_id(state, ref)
              StateKeeper.unregister_server(ref)
              {:reply, :ok, state}
            else
              {:reply, {:error, :not_found}, state}
            end
        end
    end
  end

  @impl GenServer
  def handle_cast({:cancel_start, start_ref}, state) do
    cond do
      Map.has_key?(state.pending_starts, start_ref) ->
        {entry, state} = pop_pending_start(state, start_ref)
        cleanup_await_task(entry)
        _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, entry.pid)
        StateKeeper.unregister_server(entry.id)
        {:noreply, state}

      Map.has_key?(state.recent_starts, start_ref) ->
        {recent, state} = pop_recent_start(state, start_ref)

        # Only stop the exact server started by this timed-out start_ref.
        if lookup_registered_server(recent.id) == recent.pid do
          _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, recent.pid)
          StateKeeper.unregister_server(recent.id)
        end

        {:noreply, state}

      true ->
        # The start was either skipped past its deadline or rejected as a
        # duplicate; never disturb an unrelated server or retain stale refs.
        {:noreply, state}
    end
  end

  def handle_cast(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:start_ready, start_ref, result}, state) do
    case pop_pending_start(state, start_ref) do
      {nil, state} ->
        {:noreply, state}

      {entry, state} ->
        Process.demonitor(entry.task_mon, [:flush])
        _ = Process.cancel_timer(entry.timer_ref)
        {:noreply, finish_pending_start(state, start_ref, entry, result)}
    end
  end

  def handle_info({:start_timeout, start_ref}, state) do
    case pop_pending_start(state, start_ref) do
      {nil, state} ->
        {:noreply, state}

      {entry, state} ->
        cleanup_await_task(entry)
        {:noreply, finish_pending_start(state, start_ref, entry, {:error, :init_timeout})}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    case Map.get(state.pending_by_mon, mon) do
      nil ->
        {:noreply, state}

      start_ref ->
        {entry, state} = pop_pending_start(state, start_ref)
        _ = Process.cancel_timer(entry.timer_ref)
        err = {:error, {:registrar_unavailable, reason}}
        {:noreply, finish_pending_start(state, start_ref, entry, err)}
    end
  end

  def handle_info({:prune_start_ref, start_ref}, state) do
    {_recent, state} = pop_recent_start(state, start_ref)
    {:noreply, state}
  end

  def handle_info({:retry_restore, id}, state) do
    case Map.pop(state.pending_restores, id) do
      {nil, _pending_restores} ->
        {:noreply, state}

      {%{delay_ms: delay_ms}, pending_restores} ->
        state = %{state | pending_restores: pending_restores}

        next_state =
          case StateKeeper.get_server(id) do
            {:ok, opts} ->
              attempt_restore(state, id, opts, next_restore_delay(delay_ms))

            :error ->
              state
          end

        {:noreply, next_state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start_and_await(state, start_ref, id, managed_opts, init_timeout, from) do
    case DynamicSupervisor.start_child(AB.HTTP.ServerSupervisor, {Server, managed_opts}) do
      {:ok, pid} ->
        case spawn_await_ready(state, start_ref, id, pid, init_timeout, from, :caller, nil) do
          {:ok, next_state} ->
            {:noreply, next_state}

          {:error, reason} ->
            _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, pid)
            StateKeeper.unregister_server(id)
            {:reply, {:error, {:init_unavailable, reason}}, state}
        end

      {:error, reason} ->
        StateKeeper.unregister_server(id)
        {:reply, {:error, reason}, state}
    end
  end

  defp attempt_restore(state, id, opts, delay_ms) do
    cond do
      is_pid(lookup_registered_server(id)) ->
        state

      Map.has_key?(state.pending_by_id, id) ->
        state

      true ->
        child = {Server, opts}

        with :ok <- Fault.point([:http, :server, :restore], %{server_id: id}),
             {:ok, pid} <- DynamicSupervisor.start_child(AB.HTTP.ServerSupervisor, child) do
          start_ref = make_ref()
          init_timeout = Keyword.get(opts, :init_timeout, @default_init_timeout)

          case spawn_await_ready(
                 state,
                 start_ref,
                 id,
                 pid,
                 init_timeout,
                 nil,
                 :restore,
                 delay_ms
               ) do
            {:ok, next_state} ->
              next_state

            {:error, _reason} ->
              _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, pid)
              schedule_restore_retry(state, id, delay_ms)
          end
        else
          {:error, {:already_started, _pid}} ->
            state

          {:error, _reason} ->
            schedule_restore_retry(state, id, delay_ms)
        end
    end
  end

  defp spawn_await_ready(state, start_ref, id, pid, init_timeout, from, origin, delay_ms) do
    manager = self()

    case Task.Supervisor.start_child(AB.HTTP.InitTasks, fn ->
           Label.set(:http_server_ready, id)
           result = Registrar.await_ready(id, init_timeout)
           send(manager, {:start_ready, start_ref, result})
         end) do
      {:ok, task_pid} ->
        task_mon = Process.monitor(task_pid)
        timer_ref = Process.send_after(self(), {:start_timeout, start_ref}, init_timeout)

        entry = %{
          id: id,
          pid: pid,
          from: from,
          origin: origin,
          task_pid: task_pid,
          task_mon: task_mon,
          timer_ref: timer_ref,
          delay_ms: delay_ms
        }

        {:ok, put_pending_start(state, start_ref, entry)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finish_pending_start(state, start_ref, %{origin: :caller} = entry, {:ok, _listeners}) do
    maybe_reply(entry.from, {:ok, entry.pid})
    put_recent_start(state, start_ref, entry.id, entry.pid)
  end

  defp finish_pending_start(state, _start_ref, %{origin: :restore}, {:ok, _listeners}) do
    state
  end

  defp finish_pending_start(state, _start_ref, %{origin: :caller} = entry, {:error, reason}) do
    _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, entry.pid)
    StateKeeper.unregister_server(entry.id)
    maybe_reply(entry.from, {:error, reason})
    state
  end

  defp finish_pending_start(state, _start_ref, %{origin: :restore} = entry, {:error, _reason}) do
    _ = DynamicSupervisor.terminate_child(AB.HTTP.ServerSupervisor, entry.pid)

    if StateKeeper.registered?(entry.id) do
      schedule_restore_retry(state, entry.id, entry.delay_ms || @initial_restore_delay_ms)
    else
      state
    end
  end

  defp schedule_restore_retry(state, id, delay_ms) do
    state = cancel_restore_for_id(state, id)
    timer_ref = Process.send_after(self(), {:retry_restore, id}, delay_ms)

    %{
      state
      | pending_restores:
          Map.put(state.pending_restores, id, %{timer_ref: timer_ref, delay_ms: delay_ms})
    }
  end

  defp next_restore_delay(delay_ms), do: min(delay_ms * 2, @max_restore_delay_ms)

  defp cancel_restore_for_id(state, id) do
    case Map.pop(state.pending_restores, id) do
      {nil, _pending_restores} ->
        state

      {%{timer_ref: timer_ref}, pending_restores} ->
        _ = Process.cancel_timer(timer_ref)
        %{state | pending_restores: pending_restores}
    end
  end

  defp put_pending_start(state, start_ref, entry) do
    %{
      state
      | pending_starts: Map.put(state.pending_starts, start_ref, entry),
        pending_by_id: Map.put(state.pending_by_id, entry.id, start_ref),
        pending_by_mon: Map.put(state.pending_by_mon, entry.task_mon, start_ref)
    }
  end

  defp pop_pending_start(state, start_ref) do
    case Map.pop(state.pending_starts, start_ref) do
      {nil, _pending_starts} ->
        {nil, state}

      {entry, pending_starts} ->
        next_state = %{
          state
          | pending_starts: pending_starts,
            pending_by_id: Map.delete(state.pending_by_id, entry.id),
            pending_by_mon: Map.delete(state.pending_by_mon, entry.task_mon)
        }

        {entry, next_state}
    end
  end

  defp cancel_pending_start_for_id(state, id, reply) do
    case Map.get(state.pending_by_id, id) do
      nil ->
        state

      start_ref ->
        {entry, state} = pop_pending_start(state, start_ref)
        cleanup_await_task(entry)
        maybe_reply(entry.from, reply)
        state
    end
  end

  defp cleanup_await_task(entry) do
    _ = Process.cancel_timer(entry.timer_ref)
    Process.exit(entry.task_pid, :kill)
    Process.demonitor(entry.task_mon, [:flush])
    :ok
  end

  defp put_recent_start(state, start_ref, id, pid) do
    timer_ref = Process.send_after(self(), {:prune_start_ref, start_ref}, @recent_start_ttl_ms)
    entry = %{id: id, pid: pid, timer_ref: timer_ref}
    %{state | recent_starts: Map.put(state.recent_starts, start_ref, entry)}
  end

  defp pop_recent_start(state, start_ref) do
    case Map.pop(state.recent_starts, start_ref) do
      {nil, _recent} ->
        {nil, state}

      {entry, recent} ->
        _ = Process.cancel_timer(entry.timer_ref)
        {entry, %{state | recent_starts: recent}}
    end
  end

  defp drop_recent_starts_for_id(state, id) do
    remaining =
      Enum.reduce(state.recent_starts, %{}, fn {ref, entry}, acc ->
        if entry.id == id do
          _ = Process.cancel_timer(entry.timer_ref)
          acc
        else
          Map.put(acc, ref, entry)
        end
      end)

    %{state | recent_starts: remaining}
  end

  defp find_pending_id_by_pid(state, pid) do
    case Enum.find(state.pending_starts, fn {_ref, entry} -> entry.pid == pid end) do
      {_ref, %{id: id}} -> {:ok, id}
      nil -> :error
    end
  end

  defp resolve_stop_target(ref) do
    case lookup_registered_server(ref) do
      pid when is_pid(pid) ->
        {:ok, pid, ref}

      nil ->
        resolve_custom_named_target(ref)
    end
  end

  defp resolve_custom_named_target(ref) when is_atom(ref) or is_tuple(ref) do
    with pid when is_pid(pid) <- safe_whereis(ref),
         {:ok, actual_id} <- lookup_id_by_pid(pid) do
      {:ok, pid, actual_id}
    else
      _ -> :error
    end
  end

  defp resolve_custom_named_target(_ref), do: :error

  defp safe_whereis(name) do
    GenServer.whereis(name)
  rescue
    ArgumentError -> nil
  end

  defp maybe_reply(nil, _reply), do: :ok
  defp maybe_reply(from, reply), do: GenServer.reply(from, reply)

  defp lookup_registered_server(id) do
    case Registry.lookup(AB.HTTP.Registry, {:server, id}) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp lookup_id_by_pid(pid) do
    case Registry.lookup(AB.HTTP.Registry, {:server_meta, pid}) do
      [{^pid, %{id: id}}] -> {:ok, id}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp maybe_put_sessions_table(opts, %{auth: :embedded_store}, namespace) do
    opts
    |> Keyword.put(:sessions_table, StateKeeper.sessions_table())
    |> Keyword.put(:sessions_namespace, namespace)
  end

  defp maybe_put_sessions_table(opts, _config, _namespace), do: opts

  # Compile the downstream Plug's init/1 ONCE inside a bounded task and return
  # the compiled downstream so Bandit/Pipeline never invokes init/1 a second time.
  defp preflight_plug_init(config) do
    timeout = config.init_timeout || @default_init_timeout
    parent = self()
    ref = make_ref()

    case Task.Supervisor.start_child(AB.HTTP.InitTasks, fn ->
           Label.set(:http_plug_init, config.id)

           result =
             try do
               {:ok, Pipeline.compile_downstream!(config.plug)}
             rescue
               error -> {:error, {:plug_init_failed, error}}
             catch
               kind, reason -> {:error, {:plug_init_failed, {kind, reason}}}
             end

           send(parent, {ref, result})
         end) do
      {:ok, pid} ->
        mon = Process.monitor(pid)

        receive do
          {^ref, result} ->
            Process.demonitor(mon, [:flush])
            result

          {:DOWN, ^mon, :process, ^pid, reason} ->
            {:error, {:plug_init_failed, reason}}
        after
          timeout ->
            Process.exit(pid, :kill)
            Process.demonitor(mon, [:flush])
            {:error, :init_timeout}
        end

      {:error, reason} ->
        {:error, {:init_unavailable, reason}}
    end
  end
end
