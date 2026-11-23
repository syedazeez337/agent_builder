defmodule AB.Process.Worker do
  @moduledoc false
  @behaviour :gen_statem
  require Logger

  alias AB.Process.{Framer, Transport}

  @setup_timeout 14_000
  @cleanup_timeout 8_000
  @receipt_timeout 4_000
  @retention 15_000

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
  def init({id, {owner, session, spec, options}}) do
    if Process.alive?(session.guardian) do
      init_worker(id, owner, session, spec, options)
    else
      {:stop, :guardian_unavailable}
    end
  end

  defp init_worker(id, owner, session, spec, options) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)
    Process.flag(:max_heap_size, %{size: 8_000_000, kill: true, error_logger: false})
    Process.set_label({:ab_process_child, id})
    Logger.metadata(rung: 2, component: :process_child, job_id: id)

    data = %{
      id: id,
      owner: owner,
      owner_monitor: Process.monitor(owner),
      lease: Path.join(session.dir, "r-" <> id),
      helper: session.helper,
      spec: spec,
      opts: options,
      stdin: options.stdin,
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
      task: nil,
      waiter: nil,
      events: [],
      tail: {:start, ""},
      bytes: 0,
      result: nil,
      deadline: System.monotonic_time(:millisecond) + options.timeout,
      started: System.monotonic_time()
    }

    {:ok, :starting, data,
     [
       {:next_event, :internal, :open},
       {{:timeout, :setup}, @setup_timeout, :expired},
       {{:timeout, :run}, options.timeout, :expired}
     ]}
  end

  @impl true
  def handle_event(:internal, :open, :starting, data) do
    :telemetry.execute([:ab, :process, :start], %{count: 1}, %{job_id: data.id})

    case Transport.listen() do
      {:ok, listener} -> start_helper(%{data | listener: listener})
      {:error, _} -> finish(data, {:error, :transport_failed})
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

  defp start_helper(data) do
    {:ok, {_ip, number}} = :inet.sockname(data.listener)
    token = Transport.id()

    env = [
      {"AB_PROCESS_PORT", Integer.to_string(number)},
      {"AB_PROCESS_TOKEN", token},
      {"AB_PROCESS_LEASE", data.lease}
    ]

    case Transport.helper(data.helper, "worker", data.id, env) do
      {:ok, port} ->
        monitor = Port.monitor(port)

        case Port.info(port, :os_pid) do
          {:os_pid, pid} ->
            owner = self()
            %{listener: listener, lease: path, id: id} = data
            data = %{data | port: port, port_monitor: monitor}

            case task(fn -> Transport.register(listener, owner, token, path, pid, id) end) do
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
  defp input_result(:initial, {:error, reason}, data)
       when reason in [:closed, :econnreset, :econnaborted, :epipe, :enotconn],
       do: progress(:running, close_input(data))

  defp input_result(:initial, {:error, :timeout}, data), do: stop(data, :timeout)
  defp input_result(:initial, {:error, _}, data), do: stop(data, :stdin_failed)

  defp input_result({:input, from}, :ok, data),
    do: progress(:running, data, [{:reply, from, :ok}])

  defp input_result({:input, from}, {:error, reason}, data)
       when reason in [:closed, :econnreset, :econnaborted, :epipe, :enotconn],
       do: progress(:running, close_input(data), [{:reply, from, {:error, :stdin_closed}}])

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

  defp progress(:starting, %{port_exit: true} = data, actions),
    do: finish(data, {:error, :helper_failed}, actions)

  defp progress(:stopping, %{port_exit: true, task: task} = data, actions)
       when not is_tuple(task) or elem(task, 1) != :register,
       do: finish(data, data.result, actions)

  defp progress(
         :running,
         %{port_exit: true, socket: nil, native_result: {:exit, status}} = data,
         actions
       ),
       do: finish(data, {:ok, {:exit, status}}, actions)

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
         %{events: [], waiter: from, socket: socket, armed: false} = data,
         actions
       )
       when not is_nil(from) and not is_nil(socket) do
    case :inet.setopts(socket, active: :once) do
      :ok -> {:next_state, :running, %{data | armed: true}, actions}
      {:error, _} -> stop(data, :transport_failed, actions)
    end
  end

  defp progress(phase, data, actions), do: {:next_state, phase, data, actions}

  defp stop(data, reason, actions \\ []) do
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
    # The Unix wrapper waits for the group leader, which kills its own group.
    if AB.Platform.os_family() == :windows, do: 0, else: 137
  end

  defp start_receipt(%{id: id, lease: lease} = data, actions) do
    value = receipt_value(data)

    case task(AB.Process.Receipts, {:ab_process_receipt, id}, fn ->
           Transport.outcome(lease, value)
         end) do
      {:ok, ref} ->
        {:next_state, :reconciling, %{data | task: {ref, :receipt}},
         actions ++ [{{:timeout, :receipt}, @receipt_timeout, :expired}]}

      {:error, _} ->
        finish_receipt(data, {:error, :receipt_overloaded}, actions)
    end
  end

  defp finish_receipt(data, result, actions \\ []) do
    event = if result == :ok, do: :receipt, else: :cleanup_pending
    :telemetry.execute([:ab, :process, event], %{count: 1}, %{job_id: data.id})
    terminal(%{data | task: nil}, actions ++ [{{:timeout, :receipt}, :cancel}])
  end

  defp terminal(%{owner: nil} = data, _actions) do
    report(data, data.result)
    {:stop, :normal, data}
  end

  defp terminal(data, actions) do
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
