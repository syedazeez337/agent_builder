defmodule AB.Process.Worker do
  @moduledoc false
  @behaviour :gen_statem
  require Logger

  alias AB.Platform.Executable.Launch
  alias AB.Process.{Admissions, Framer, Guardian, Transport, WarmPool, WinDaemon}

  @setup_timeout 14_000
  @cleanup_timeout 8_000
  @receipt_timeout 6_000
  @retention 15_000
  # macOS can report :eprototype or :eshutdown during concurrent TCP teardown.
  @stdin_closed [:closed, :econnreset, :econnaborted, :epipe, :enotconn, :eshutdown, :eprototype]

  def child_spec(args) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      shutdown: 2_000
    }
  end

  def start_link(args) do
    id = Transport.id()
    name = {:via, Registry, {AB.Process.Registry, id}}
    :gen_statem.start_link(name, __MODULE__, {id, args}, [])
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({id, {owner, token, session, admission_deadline}}) do
    now = System.monotonic_time(:millisecond)

    cond do
      not Process.alive?(owner) -> :ignore
      now > admission_deadline -> :ignore
      not Process.alive?(session.guardian) -> {:stop, :guardian_unavailable}
      not Admissions.claim(token) -> :ignore
      true -> init_worker(id, owner, token, session, admission_deadline, now)
    end
  end

  defp init_worker(id, owner, token, session, admission_deadline, now) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)
    Process.flag(:max_heap_size, %{size: 8_000_000, kill: true, error_logger: false})
    Process.set_label({:ab_process_child, id})
    Logger.metadata(rung: 2, component: :process_child, job_id: id)

    data = %{
      id: id,
      owner: owner,
      owner_monitor: Process.monitor(owner),
      guardian: session.guardian,
      lease: Transport.lease_path(session.dir, id),
      helper: session.helper,
      admission_token: token,
      admission_deadline: admission_deadline,
      spec: nil,
      opts: nil,
      stdin: :close,
      listener: nil,
      input: nil,
      socket: nil,
      port: nil,
      port_monitor: nil,
      port_exit: false,
      port_status: nil,
      native_result: nil,
      registered: false,
      not_launched: false,
      accepts_input: false,
      armed: false,
      daemon_mode: false,
      daemon_stdin_waiter: nil,
      task: nil,
      waiter: nil,
      events: [],
      tail: {:start, ""},
      bytes: 0,
      result: nil,
      deadline: nil,
      started: System.monotonic_time()
    }

    wait_ms = max(admission_deadline - now, 0) + 250
    {:ok, :awaiting_ack, data, [{{:timeout, :admission}, wait_ms, :expired}]}
  end

  @impl true
  def handle_event(
        {:call, {owner, _} = from},
        {:ack_admission, token, spec, options},
        :awaiting_ack,
        %{owner: owner, admission_token: token} = data
      ) do
    now = System.monotonic_time(:millisecond)

    if now <= data.admission_deadline do
      data = %{
        data
        | admission_token: nil,
          spec: spec,
          opts: options,
          stdin: options.stdin,
          deadline: now + options.timeout,
          started: System.monotonic_time()
      }

      {:next_state, :starting, data,
       [
         {:reply, from, :ok},
         {{:timeout, :admission}, :cancel},
         {:next_event, :internal, :open},
         {{:timeout, :setup}, @setup_timeout, :expired},
         {{:timeout, :run}, options.timeout, :expired}
       ]}
    else
      {:stop_and_reply, :normal, [{:reply, from, {:error, :admission_timeout}}], data}
    end
  end

  def handle_event(
        :info,
        {:abort_admission, token},
        :awaiting_ack,
        %{admission_token: token} = data
      ) do
    {:stop, :normal, data}
  end

  def handle_event({:timeout, :admission}, :expired, :awaiting_ack, data) do
    {:stop, :normal, data}
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _, _},
        :awaiting_ack,
        %{owner_monitor: ref} = data
      ) do
    {:stop, :normal, data}
  end

  def handle_event({:call, {owner, _} = from}, :cancel, :awaiting_ack, %{owner: owner} = data) do
    {:stop_and_reply, :normal, [{:reply, from, :ok}], data}
  end

  def handle_event({:call, {owner, _} = from}, _event, :awaiting_ack, %{owner: owner}) do
    {:keep_state_and_data, [{:reply, from, {:error, :not_ready}}]}
  end

  def handle_event(:internal, :open, :starting, data) do
    :telemetry.execute([:ab, :process, :start], %{count: 1}, %{job_id: data.id})

    case maybe_start_via_win_daemon(data) do
      {:ok, next_data} ->
        progress(:running, next_data)

      :fallback ->
        with :ok <- Guardian.track_worker(data.id, self(), data.guardian),
             {:ok, listener} <- Transport.listen() do
          start_helper(%{data | listener: listener})
        else
          {:error, :guardian_unavailable} -> finish(data, {:error, :guardian_unavailable})
          {:error, _} -> finish(data, {:error, :transport_failed})
        end
    end
  end

  def handle_event(
        :info,
        {ref, {:ok, {input_socket, output}}},
        :starting,
        %{task: {ref, :register}} = data
      ) do
    Process.demonitor(ref, [:flush])
    :gen_tcp.close(data.listener)
    {wire, input} = data.spec

    data = %{
      data
      | listener: nil,
        input: input_socket,
        socket: output,
        spec: input,
        task: nil,
        registered: true
    }

    case task(fn -> Transport.send_spec(input_socket, wire) end) do
      {:ok, ref} -> progress(:running, %{data | task: {ref, :spec}})
      {:error, reason} -> stop(%{data | not_launched: true}, reason)
    end
  end

  def handle_event(:info, {ref, result}, :stopping, %{task: {ref, :register}} = data) do
    Process.demonitor(ref, [:flush])

    data =
      case result do
        {:ok, {input, output}} ->
          close_socket(input)
          close_socket(output)
          %{data | registered: true, not_launched: true}

        {:error, _} ->
          data
      end

    progress(:stopping, %{data | task: nil})
  end

  def handle_event(
        :info,
        {ref, {:error, {:state_file, _}}},
        :starting,
        %{task: {ref, :register}} = data
      ) do
    Process.demonitor(ref, [:flush])
    stop(%{data | task: nil}, :state_unwritable)
  end

  def handle_event(:info, {ref, {:error, _}}, :starting, %{task: {ref, :register}} = data) do
    Process.demonitor(ref, [:flush])
    stop(%{data | task: nil}, :registration_failed)
  end

  def handle_event(:info, {ref, result}, :running, %{task: {ref, kind}} = data) do
    Process.demonitor(ref, [:flush])
    data = %{data | task: nil}
    input_result(kind, result, data)
  end

  def handle_event(:info, {port, {:data, {:eol, "INPUT"}}}, :running, %{port: port} = data) do
    initial_input(%{data | accepts_input: true})
  end

  def handle_event(:info, {:DOWN, ref, :process, _, _}, :finished, %{owner_monitor: ref} = data),
    do: {:stop, :normal, data}

  def handle_event(:info, {:DOWN, ref, :process, _, _}, phase, %{owner_monitor: ref} = data)
      when phase in [:stopping, :reconciling] do
    {:keep_state, owner_gone(data)}
  end

  def handle_event(:info, {:DOWN, ref, :process, _, _}, phase, %{owner_monitor: ref} = data)
      when phase in [:starting, :running] do
    stop(owner_gone(data), :owner_down)
  end

  def handle_event(:info, {ref, result}, :reconciling, %{task: {ref, :receipt}} = data) do
    Process.demonitor(ref, [:flush])
    finish_receipt(data, result)
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _, _},
        :reconciling,
        %{task: {ref, :receipt}} = data
      ) do
    finish_receipt(data, {:error, :receipt_failed})
  end

  def handle_event({:timeout, :receipt}, :expired, :reconciling, %{task: {ref, :receipt}} = data) do
    Process.demonitor(ref, [:flush])
    finish_receipt(data, {:error, :receipt_timeout})
  end

  def handle_event({:timeout, :registration}, :expired, :stopping, data) do
    finish(data, data.result)
  end

  def handle_event({:timeout, :cleanup}, :expired, :stopping, %{task: {_, :register}} = data) do
    close_port(data.port)
    # Registration may have committed while cancellation was closing its sockets.
    {:keep_state, %{data | port: nil, port_exit: true},
     [{{:timeout, :registration}, @setup_timeout, :expired}]}
  end

  def handle_event({:timeout, :cleanup}, :expired, :stopping, data) do
    finish(data, data.result)
  end

  def handle_event({:timeout, :retain}, :expired, :finished, data) do
    {:stop, :normal, data}
  end

  def handle_event(:info, {:DOWN, ref, :process, _, _}, phase, %{task: {ref, kind}} = data)
      when phase in [:starting, :running] do
    data = %{data | task: nil}

    case kind do
      :register -> stop(data, :registration_failed)
      _ -> input_result(kind, {:error, :transport_failed}, data)
    end
  end

  def handle_event(:info, {:DOWN, ref, :process, _, _}, phase, %{task: {ref, :register}} = data)
      when phase == :stopping,
      do: progress(phase, %{data | task: nil})

  def handle_event(:info, {port, {:data, {:eol, "EXIT " <> status}}}, phase, %{port: port} = data)
      when phase in [:starting, :running, :stopping] do
    case Integer.parse(status) do
      {value, ""} when value >= 0 ->
        progress(phase, %{data | native_result: {:exit, value}})

      _ ->
        stop(data, :helper_failed)
    end
  end

  def handle_event(:info, {port, {:data, {:eol, "JOB_FAILED"}}}, phase, %{port: port} = data)
      when phase in [:starting, :running, :stopping] do
    progress(phase, %{data | native_result: :job_object_failed, not_launched: true})
  end

  def handle_event(:info, {port, {:data, {:eol, message}}}, phase, %{port: port} = data)
      when phase in [:starting, :running, :stopping] and message in ["SPAWN", "CLEAN"] do
    native_result = if message == "SPAWN", do: :spawn_failed, else: :clean
    progress(phase, %{data | native_result: native_result})
  end

  def handle_event(:info, {port, {:exit_status, status}}, phase, %{port: port} = data)
      when phase in [:starting, :running, :stopping],
      do: progress(phase, %{data | port_exit: true, port_status: status})

  def handle_event(:info, {:DOWN, ref, :port, _, _}, phase, %{port_monitor: ref} = data)
      when phase in [:starting, :running, :stopping],
      do: progress(phase, %{data | port_exit: true})

  def handle_event(
        :info,
        {:win_daemon, id, :input_ready},
        :running,
        %{id: id, daemon_mode: true} = data
      ) do
    initial = data.opts.launch.stdin

    if initial != "" do
      _ = WinDaemon.write_stdin(id, initial)
      if data.stdin == :close, do: WinDaemon.close_stdin(id)
    end

    progress(:running, %{data | accepts_input: true, spec: nil}, [{{:timeout, :setup}, :cancel}])
  end

  def handle_event(
        :info,
        {:win_daemon, id, {:data, bytes}},
        :running,
        %{id: id, daemon_mode: true} = data
      ) do
    size = data.bytes + byte_size(bytes)

    if size <= data.opts.max_output_bytes do
      {events, tail} = Framer.feed(bytes, data.opts.format, data.opts.max_line_bytes, data.tail)
      all_events = data.events ++ events
      data = %{data | events: all_events, tail: tail, bytes: size}

      case List.last(events) do
        {:error, reason} -> stop(%{data | events: Enum.drop(all_events, -1)}, reason)
        _ -> progress(:running, data)
      end
    else
      stop(data, :output_limit)
    end
  end

  def handle_event(
        :info,
        {:win_daemon, id, :stdin_ack},
        :running,
        %{id: id, daemon_mode: true} = data
      ) do
    case data.daemon_stdin_waiter do
      nil ->
        :keep_state_and_data

      from ->
        progress(:running, %{data | daemon_stdin_waiter: nil}, [{:reply, from, :ok}])
    end
  end

  def handle_event(
        :info,
        {:win_daemon, id, :stdin_closed},
        :running,
        %{id: id, daemon_mode: true} = data
      ) do
    case data.daemon_stdin_waiter do
      nil ->
        progress(:running, %{data | stdin: :close})

      from ->
        progress(:running, %{data | stdin: :close, daemon_stdin_waiter: nil}, [
          {:reply, from, {:error, :stdin_closed}}
        ])
    end
  end

  def handle_event(
        :info,
        {:win_daemon, id, {:exit, code}},
        :running,
        %{id: id, daemon_mode: true} = data
      ) do
    flushed = Framer.finish(data.tail, data.opts.format, data.opts.max_line_bytes)
    all_events = data.events ++ flushed
    data = %{data | events: all_events, tail: ""}

    case List.last(flushed) do
      {:error, reason} ->
        finish(%{data | events: Enum.drop(all_events, -1)}, {:error, reason})

      _ ->
        finish(data, {:ok, {:exit, code}})
    end
  end

  def handle_event(
        :info,
        {:win_daemon, id, {:exit, _code}},
        :stopping,
        %{id: id, daemon_mode: true} = data
      ) do
    finish(data, data.result)
  end

  def handle_event(
        :info,
        {:win_daemon, id, :spawn_failed},
        phase,
        %{id: id, daemon_mode: true} = data
      )
      when phase in [:starting, :running, :stopping] do
    finish(data, {:error, :spawn_failed})
  end

  def handle_event(
        :info,
        {:win_daemon, id, :cancelled},
        phase,
        %{id: id, daemon_mode: true} = data
      )
      when phase in [:starting, :running, :stopping] do
    finish(data, data.result || {:error, :cancelled})
  end

  def handle_event(
        :info,
        {:win_daemon, id, :daemon_crashed},
        phase,
        %{id: id, daemon_mode: true} = data
      )
      when phase in [:starting, :running, :stopping] do
    finish(data, data.result || {:error, :helper_failed})
  end

  def handle_event(:info, {:tcp, socket, bytes}, :running, %{socket: socket} = data) do
    size = data.bytes + byte_size(bytes)
    data = %{data | armed: false}

    if size <= data.opts.max_output_bytes do
      {events, tail} = Framer.feed(bytes, data.opts.format, data.opts.max_line_bytes, data.tail)
      data = %{data | events: events, tail: tail, bytes: size}

      case List.last(events) do
        {:error, reason} -> stop(%{data | events: Enum.drop(events, -1)}, reason)
        _ -> progress(:running, data)
      end
    else
      stop(data, :output_limit)
    end
  end

  def handle_event(:info, {:tcp_closed, socket}, :running, %{socket: socket} = data) do
    events = data.events ++ Framer.finish(data.tail, data.opts.format, data.opts.max_line_bytes)
    data = %{data | socket: nil, events: events, tail: ""}

    case List.last(events) do
      {:error, reason} -> stop(%{data | events: Enum.drop(events, -1)}, reason)
      _ -> progress(:running, data)
    end
  end

  def handle_event(:info, {:tcp_error, socket, _}, :running, %{socket: socket} = data),
    do: stop(data, :transport_failed)

  def handle_event({:call, {pid, _} = from}, _event, _phase, %{owner: owner})
      when pid != owner,
      do: {:keep_state_and_data, [{:reply, from, {:error, :not_owner}}]}

  def handle_event({:call, from}, {:next, timeout}, phase, data),
    do: progress(phase, %{data | waiter: from}, [{{:timeout, :read}, timeout, :expired}])

  def handle_event({:call, from}, :cancel, phase, data) when phase in [:starting, :running],
    do: stop(%{data | events: []}, :cancelled, [{:reply, from, :ok}])

  def handle_event({:call, from}, :cancel, _phase, _data),
    do: {:keep_state_and_data, [{:reply, from, :ok}]}

  def handle_event({:call, from}, {:input, input}, :running, %{daemon_mode: true} = data) do
    cond do
      data.stdin == :close ->
        {:keep_state_and_data, [{:reply, from, {:error, :stdin_closed}}]}

      not is_nil(data.daemon_stdin_waiter) or not data.accepts_input ->
        {:keep_state_and_data, [{:reply, from, {:error, :stdin_busy}}]}

      input == :close ->
        WinDaemon.close_stdin(data.id)
        {:keep_state, %{data | stdin: :close}, [{:reply, from, :ok}]}

      true ->
        case WinDaemon.write_stdin(data.id, input) do
          :ok -> {:keep_state, %{data | daemon_stdin_waiter: from}}
          {:error, reason} -> {:keep_state_and_data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:input, input}, :running, data) do
    cond do
      data.stdin == :close or is_nil(data.input) ->
        {:keep_state_and_data, [{:reply, from, {:error, :stdin_closed}}]}

      not is_nil(data.task) or not data.accepts_input ->
        {:keep_state_and_data, [{:reply, from, {:error, :stdin_busy}}]}

      true ->
        socket = data.input

        case task(fn -> Transport.write_input(socket, input) end) do
          {:ok, ref} ->
            stdin = if input == :close, do: :close, else: :open
            {:keep_state, %{data | task: {ref, {:input, from}}, stdin: stdin}}

          {:error, reason} ->
            {:keep_state_and_data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:input, _}, :starting, _data),
    do: {:keep_state_and_data, [{:reply, from, {:error, :stdin_busy}}]}

  def handle_event({:call, from}, {:input, _}, _phase, _data),
    do: {:keep_state_and_data, [{:reply, from, {:error, :stdin_closed}}]}

  def handle_event({:timeout, :setup}, :expired, phase, data) when phase in [:starting, :running],
    do: stop(data, :setup_timeout)

  def handle_event({:timeout, :run}, :expired, phase, data) when phase in [:starting, :running],
    do: stop(data, :timeout)

  def handle_event({:timeout, :read}, :expired, _phase, %{waiter: from} = data)
      when not is_nil(from),
      do: {:keep_state, %{data | waiter: nil}, [{:reply, from, {:error, :receive_timeout}}]}

  def handle_event(:info, _message, _phase, _data), do: :keep_state_and_data
  def handle_event({:timeout, _}, :expired, _phase, _data), do: :keep_state_and_data

  @impl true
  def terminate(_reason, _phase, data) do
    if data.daemon_mode, do: WinDaemon.cancel(data.id)
    signal(data.port)
    close_port(data.port)
    close_socket(data.input)
    close_socket(data.socket)
    close_socket(data.listener)
    :ok
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:data, :reason] -> {key, :redacted}
      {key, _} when key in [:queue, :postponed, :log] -> {key, []}
      entry -> entry
    end)
  end

  defp maybe_start_via_win_daemon(%{id: id, opts: %{launch: %Launch{} = launch} = opts} = data) do
    if WinDaemon.ready?() do
      daemon_opts = %{
        cwd: opts.cwd,
        env_mode: opts.env_mode,
        stdin_close: data.stdin == :close and launch.stdin == ""
      }

      case WinDaemon.launch(id, self(), launch, daemon_opts) do
        :ok -> {:ok, %{data | daemon_mode: true}}
        {:error, _} -> :fallback
      end
    else
      :fallback
    end
  end

  defp maybe_start_via_win_daemon(_data), do: :fallback

  defp start_helper(data) do
    {:ok, {_ip, number}} = :inet.sockname(data.listener)
    token = Transport.id()

    env = [
      {"AB_PROCESS_PORT", Integer.to_string(number)},
      {"AB_PROCESS_TOKEN", token},
      {"AB_PROCESS_LEASE", data.lease}
    ]

    {helper_result, expected_cmd_id} =
      if Application.get_env(:ab_process, :warm_pool_enabled, true) do
        case WarmPool.checkout(self(), number, token, data.lease) do
          {:ok, %{id: pool_id, port: port}} ->
            {{:ok, port}, pool_id}

          :empty ->
            {Transport.helper(data.helper, "worker", data.id, env), data.id}
        end
      else
        {Transport.helper(data.helper, "worker", data.id, env), data.id}
      end

    case helper_result do
      {:ok, port} ->
        monitor = Port.monitor(port)

        case Port.info(port, :os_pid) do
          {:os_pid, pid} ->
            owner = self()
            %{listener: listener, lease: path} = data
            data = %{data | port: port, port_monitor: monitor}

            case task(fn ->
                   Transport.register(listener, owner, token, path, pid, expected_cmd_id)
                 end) do
              {:ok, ref} -> {:keep_state, %{data | task: {ref, :register}}}
              {:error, reason} -> stop(data, reason)
            end

          nil ->
            finish(data, {:error, :helper_failed})
        end

      {:error, reason} ->
        finish(data, {:error, reason})
    end
  end

  defp task(fun), do: task(AB.Process.Tasks, :ab_process_io, fun)

  defp task(pool, label, fun) do
    owner = self()

    case Task.Supervisor.start_child(pool, fn ->
           Process.set_label(label)

           receive do
             {:run, ref} -> send(owner, {ref, fun.()})
           after
             2_000 -> :ok
           end
         end) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        send(pid, {:run, ref})
        {:ok, ref}

      {:error, :max_children} ->
        {:error, :overloaded}

      {:error, _} ->
        {:error, :unavailable}
    end
  end

  defp input_result(:spec, :ok, data), do: initial_input(data)
  defp input_result(:spec, {:error, _}, data), do: stop(data, :registration_failed)
  defp input_result(:initial, :ok, data), do: progress(:running, data)

  # A program may exit without consuming every input byte.
  defp input_result(:initial, {:error, reason}, data) when reason in @stdin_closed do
    progress(:running, close_input(data))
  end

  defp input_result(:initial, {:error, :timeout}, data), do: stop(data, :timeout)
  defp input_result(:initial, {:error, _}, data), do: stop(data, :stdin_failed)

  defp input_result({:input, from}, :ok, data),
    do: progress(:running, data, [{:reply, from, :ok}])

  defp input_result({:input, from}, {:error, reason}, data) when reason in @stdin_closed do
    progress(:running, close_input(data), [{:reply, from, {:error, :stdin_closed}}])
  end

  defp input_result({:input, from}, {:error, _}, data),
    do: stop(data, :stdin_failed, [{:reply, from, {:error, :stdin_failed}}])

  defp initial_input(%{task: nil, accepts_input: true, spec: "", stdin: :open} = data) do
    progress(:running, %{data | spec: nil}, [{{:timeout, :setup}, :cancel}])
  end

  defp initial_input(%{task: nil, accepts_input: true, spec: input, input: socket} = data)
       when is_binary(input) and not is_nil(socket) do
    stdin = data.stdin
    deadline = data.deadline

    case task(fn -> Transport.send_initial(socket, input, stdin, deadline) end) do
      {:ok, ref} ->
        progress(:running, %{data | spec: nil, task: {ref, :initial}}, [
          {{:timeout, :setup}, :cancel}
        ])

      {:error, reason} ->
        stop(data, reason)
    end
  end

  defp initial_input(%{accepts_input: true, input: nil} = data) do
    progress(:running, %{data | spec: nil}, [{{:timeout, :setup}, :cancel}])
  end

  defp initial_input(data), do: progress(:running, data)

  defp progress(phase, data, actions \\ [])

  defp progress(:starting, %{port_exit: true, task: {_, :register}} = data, actions),
    do: stop(data, :helper_failed, actions)

  defp progress(phase, %{port_exit: true, native_result: :job_object_failed} = data, actions)
       when phase in [:starting, :running],
       do: finish(data, {:error, :job_object_failed}, actions)

  defp progress(:starting, %{port_exit: true} = data, actions),
    do: finish(data, {:error, :helper_failed}, actions)

  defp progress(:stopping, %{port_exit: true, task: task} = data, actions)
       when not is_tuple(task) or elem(task, 1) != :register,
       do: finish(data, data.result, actions)

  defp progress(
         :running,
         %{port_exit: true, socket: nil, native_result: {:exit, status}, task: task} = data,
         actions
       )
       when not is_tuple(task) or not is_tuple(elem(task, 1)) do
    finish(data, {:ok, {:exit, status}}, actions)
  end

  defp progress(:running, %{port_exit: true, native_result: :spawn_failed} = data, actions),
    do: finish(data, {:error, :spawn_failed}, actions)

  defp progress(:running, %{port_exit: true, native_result: result} = data, actions)
       when result in [nil, :clean],
       do: finish(data, {:error, :helper_failed}, actions)

  defp progress(phase, %{events: [event | rest], waiter: from} = data, actions)
       when not is_nil(from) do
    {:next_state, phase, %{data | events: rest, waiter: nil},
     actions ++ [{{:timeout, :read}, :cancel}, {:reply, from, {:ok, event}}]}
  end

  defp progress(:finished, %{waiter: from} = data, actions) when not is_nil(from),
    do: {:stop_and_reply, :normal, replies(actions, from, data.result), data}

  defp progress(
         :running,
         %{
           events: [],
           waiter: from,
           socket: socket,
           armed: false,
           accepts_input: true,
           spec: nil
         } = data,
         actions
       )
       when not is_nil(from) and not is_nil(socket) do
    case :inet.setopts(socket, active: :once) do
      :ok -> {:next_state, :running, %{data | armed: true}, actions}
      {:error, _} -> stop(data, :transport_failed, actions)
    end
  end

  defp progress(phase, data, actions), do: {:next_state, phase, data, actions}

  defp stop(%{daemon_mode: true} = data, reason, actions) do
    WinDaemon.cancel(data.id)
    {data, actions} = finish_input(data, actions)

    progress(
      :stopping,
      %{data | result: {:error, reason}},
      actions ++ [{{:timeout, :cleanup}, @cleanup_timeout, :expired}]
    )
  end

  defp stop(data, reason, actions) do
    signal(data.port)
    close_socket(data.listener)
    {data, actions} = finish_input(data, actions)
    data = close_input(data)

    progress(
      :stopping,
      %{data | listener: nil, result: {:error, reason}},
      actions ++ [{{:timeout, :cleanup}, @cleanup_timeout, :expired}]
    )
  end

  defp finish(data, result, actions \\ []) do
    close_port(data.port)
    close_socket(data.input)
    close_socket(data.socket)
    close_socket(data.listener)
    {data, actions} = finish_input(data, actions)

    data = %{
      data
      | port: nil,
        input: nil,
        socket: nil,
        listener: nil,
        spec: nil,
        task: nil,
        result: result
    }

    actions =
      actions ++
        [
          {{:timeout, :setup}, :cancel},
          {{:timeout, :run}, :cancel},
          {{:timeout, :cleanup}, :cancel},
          {{:timeout, :registration}, :cancel}
        ]

    if data.registered, do: start_receipt(data, actions), else: terminal(data, actions)
  end

  defp stop(data, reason), do: stop(data, reason, [])

  defp finish_input(%{daemon_stdin_waiter: from} = data, actions) when not is_nil(from) do
    {%{data | daemon_stdin_waiter: nil}, [{:reply, from, {:error, :stdin_closed}} | actions]}
  end

  defp finish_input(%{task: {ref, {:input, from}}} = data, actions) do
    Process.demonitor(ref, [:flush])
    {%{data | task: nil}, [{:reply, from, {:error, :stdin_closed}} | actions]}
  end

  defp finish_input(data, actions), do: {data, actions}

  defp receipt_value(%{not_launched: true}), do: "not_launched"

  # CLEAN is sent only after the native helper has verified target cleanup.
  defp receipt_value(%{native_result: :clean}), do: "clean"

  defp receipt_value(%{port_status: status, native_result: result})
       when not is_nil(result) do
    if status == expected_port_status() do
      case result do
        {:exit, code} -> "exit #{code}"
        :spawn_failed -> "spawn_failed"
      end
    else
      :recorded
    end
  end

  defp receipt_value(_data), do: :recorded

  defp expected_port_status do
    # The Unix outer helper exits 137 after killing the group leader's tree.
    if AB.Platform.os_family() == :windows, do: 0, else: 137
  end

  defp start_receipt(%{id: id, lease: lease, guardian: guardian} = data, actions) do
    value = receipt_value(data)

    case task(AB.Process.Receipts, {:ab_process_receipt, id}, fn ->
           reconcile_lease(id, lease, value, guardian)
         end) do
      {:ok, ref} ->
        {:next_state, :reconciling, %{data | task: {ref, :receipt}},
         actions ++ [{{:timeout, :receipt}, @receipt_timeout, :expired}]}

      {:error, _} ->
        finish_receipt(data, {:error, :receipt_overloaded}, actions)
    end
  end

  defp reconcile_lease(id, lease, :recorded, guardian) do
    case Transport.outcome(lease, :recorded) do
      :ok ->
        :ok

      {:error, _} = err ->
        # When the worker helper dies without a verified cleanup receipt, ask the
        # live guardian to reap the lease immediately before releasing the slot.
        case Guardian.reap_lease(id, @receipt_timeout - 500, guardian) do
          :ok -> :ok
          _ -> err
        end
    end
  end

  defp reconcile_lease(_id, lease, value, _guardian), do: Transport.outcome(lease, value)

  defp finish_receipt(data, result, actions \\ []) do
    if result != :ok and data.registered do
      case Guardian.schedule_reap(data.id, 500, data.guardian) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to schedule lease reap", job_id: data.id, reason: reason)
      end
    end

    event = if result == :ok, do: :receipt, else: :cleanup_pending
    :telemetry.execute([:ab, :process, event], %{count: 1}, %{job_id: data.id})
    terminal(%{data | task: nil}, actions ++ [{{:timeout, :receipt}, :cancel}])
  end

  defp terminal(%{owner: nil} = data, _actions) do
    Guardian.untrack_worker(data.id, self(), data.guardian)
    Registry.unregister(AB.Process.Registry, data.id)
    report(data, data.result)
    {:stop, :normal, data}
  end

  defp terminal(data, actions) do
    Guardian.untrack_worker(data.id, self(), data.guardian)
    Registry.unregister(AB.Process.Registry, data.id)
    report(data, data.result)
    progress(:finished, data, actions ++ [{{:timeout, :retain}, @retention, :expired}])
  end

  defp owner_gone(data) do
    %{data | owner: nil, waiter: nil, events: [], result: {:error, :owner_down}}
  end

  defp report(data, result) do
    outcome =
      case result do
        {:ok, {:exit, status}} -> %{outcome: :exit, status: status}
        {:error, reason} -> %{outcome: :error, reason: reason}
      end

    metadata = Map.put(outcome, :job_id, data.id)
    {:message_queue_len, mailbox_length} = Process.info(self(), :message_queue_len)

    measurements = %{
      duration: System.monotonic_time() - data.started,
      bytes: data.bytes,
      mailbox_length: mailbox_length
    }

    :telemetry.execute([:ab, :process, :stop], measurements, metadata)
    Logger.debug("Process stream finished", metadata)
  end

  defp replies(actions, from, result) do
    Enum.filter(actions, &match?({:reply, _, _}, &1)) ++ [{:reply, from, result}]
  end

  defp signal(port) when is_port(port) do
    Port.command(port, "stop\n", [:nosuspend])
  rescue
    ArgumentError -> false
  end

  defp signal(nil), do: false

  defp close_port(port) when is_port(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp close_port(nil), do: :ok

  defp close_socket(nil), do: :ok
  defp close_socket(socket), do: :gen_tcp.close(socket)

  defp close_input(data) do
    close_socket(data.input)
    %{data | input: nil, stdin: :close}
  end
end
