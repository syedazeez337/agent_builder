defmodule AB.Process.WorkerLifecycleTest do
  use ExUnit.Case, async: false

  alias AB.Process.Worker

  test "a deadline replies to an in-flight stdin writer before native cleanup" do
    from = {self(), make_ref()}
    ref = make_ref()

    state = %{
      port: nil,
      input: nil,
      stdin: :open,
      listener: nil,
      port_exit: false,
      task: {ref, {:input, from}},
      result: nil,
      waiter: nil
    }

    assert {:next_state, :stopping, %{task: nil, result: {:error, :timeout}}, actions} =
             Worker.handle_event({:timeout, :run}, :expired, :running, state)

    assert {:reply, from, {:error, :stdin_closed}} in actions
  end

  @tag :tmp_dir
  test "port loss can reconcile a durable native receipt without an exit status", %{tmp_dir: dir} do
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    File.write!(lease <> ".done", "clean\n")
    tag = watch(:receipt)
    ref = make_ref()
    state = %{cleanup_state(lease) | native_result: nil, port_monitor: ref}

    assert {:next_state, :finished, %{result: {:error, :cancelled}}, _} = finish_port(state, ref)

    assert_receive {^tag, "receipt"}, 2_000
    refute File.exists?(lease)
    refute File.exists?(lease <> ".done")
  end

  @tag :tmp_dir
  test "a verified CLEAN report can publish a receipt without an exit status", %{tmp_dir: dir} do
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    tag = watch(:receipt)
    ref = make_ref()
    state = %{cleanup_state(lease) | port_monitor: ref}

    assert {:next_state, :finished, _, _} = finish_port(state, ref)

    assert_receive {^tag, "receipt"}, 2_000
    refute File.exists?(lease)
  end

  @tag :tmp_dir
  test "an incomplete receipt leaves cleanup pending after port loss", %{tmp_dir: dir} do
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    File.write!(lease <> ".done", "cle")
    tag = watch(:cleanup_pending)
    ref = make_ref()
    state = %{cleanup_state(lease) | native_result: nil, port_monitor: ref}

    assert {:next_state, :finished, _, _} = finish_port(state, ref)

    assert_receive {^tag, "receipt"}, 2_000
    assert File.read!(lease) == "identity"
  end

  @tag :tmp_dir
  test "owner down waits for cleanup and reports a missing native receipt before stopping", %{
    tmp_dir: dir
  } do
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    port_ref = make_ref()
    owner_ref = make_ref()

    state = %{
      cleanup_state(lease)
      | port_monitor: port_ref,
        owner_monitor: owner_ref,
        native_result: nil
    }

    tag = watch(:cleanup_pending)

    assert {:keep_state, %{owner: nil} = stopping} =
             Worker.handle_event(
               :info,
               {:DOWN, owner_ref, :process, self(), :killed},
               :stopping,
               state
             )

    assert {:stop, :normal, _} = finish_port(stopping, port_ref)
    assert_receive {^tag, "receipt"}, 1_000
    assert File.read!(lease) == "identity"
  end

  @tag :tmp_dir
  test "an unregistered helper's CLEAN report cannot publish a receipt", %{tmp_dir: dir} do
    tag = watch(:receipt)
    ref = make_ref()
    lease = Path.join(dir, "unused")
    state = %{cleanup_state(lease) | registered: false, port_monitor: ref}

    assert {:next_state, :finished, _, _} =
             Worker.handle_event(:info, {:DOWN, ref, :port, nil, :normal}, :stopping, state)

    refute File.exists?(lease <> ".done")
    refute_receive {^tag, "receipt"}
  end

  test "input EOF while awaiting an acknowledgement leaves output running" do
    from = {self(), make_ref()}
    ref = make_ref()
    {input, peer} = connected_sockets()
    :gen_tcp.close(peer)

    state = %{input: input, stdin: :open, task: {ref, {:input, from}}, events: [], waiter: nil}

    assert {:next_state, :running, %{input: nil, task: nil, stdin: :close}, actions} =
             Worker.handle_event(:info, {ref, {:error, :closed}}, :running, state)

    assert {:reply, from, {:error, :stdin_closed}} in actions
  end

  test "stopping a partial launch closes input to wake the native frame reader" do
    {input, peer} = connected_sockets()
    {output, output_peer} = connected_sockets()

    state = %{
      port: nil,
      input: input,
      listener: nil,
      socket: output,
      stdin: :open,
      task: {make_ref(), :spec},
      port_exit: false,
      waiter: nil,
      result: nil
    }

    assert {:next_state, :stopping, %{input: nil, socket: ^output}, _} =
             Worker.handle_event({:timeout, :setup}, :expired, :running, state)

    assert :gen_tcp.recv(peer, 0, 1_000) == {:error, :closed}
    assert :ok = :gen_tcp.send(output_peer, "still open")
    assert {:ok, "still open"} = :gen_tcp.recv(output, 0, 1_000)
  end

  @tag :tmp_dir
  test "late registration and a CLEAN report share one receipt task", %{tmp_dir: dir} do
    {input, input_peer} = connected_sockets()
    {output, output_peer} = connected_sockets()
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    tag = watch(:receipt)
    pending = watch(:cleanup_pending)
    registration = make_ref()

    state = %{
      cleanup_state(lease)
      | registered: false,
        task: {registration, :register},
        port_exit: true
    }

    assert {:next_state, :reconciling, %{task: {receipt, :receipt}} = data, _} =
             Worker.handle_event(:info, {registration, {:ok, {input, output}}}, :stopping, state)

    assert :gen_tcp.recv(input_peer, 0, 1_000) == {:error, :closed}
    assert :gen_tcp.recv(output_peer, 0, 1_000) == {:error, :closed}
    assert_receive {^receipt, :ok}, 2_000

    assert {:next_state, :finished, _, _} =
             Worker.handle_event(:info, {receipt, :ok}, :reconciling, data)

    assert_receive {^tag, "receipt"}, 1_000
    refute File.exists?(lease)
    refute_receive {^pending, "receipt"}
    refute_receive {^tag, "receipt"}
  end

  test "a stale guardian session cannot start a worker" do
    guardian = start_supervised!({Agent, fn -> nil end})
    :ok = stop_supervised(Agent)

    assert {:stop, :guardian_unavailable} =
             Worker.init({"job", {self(), %{guardian: guardian}, nil, nil}})
  end

  test "a saturated I/O supervisor returns overload without crashing the worker" do
    fill_pool(AB.Process.Tasks, 64)
    from = {self(), make_ref()}
    state = %{owner: self(), stdin: :open, input: :socket, task: nil, accepts_input: true}

    assert {:keep_state_and_data, [{:reply, ^from, {:error, :overloaded}}]} =
             Worker.handle_event({:call, from}, {:input, "data"}, :running, state)
  end

  @tag :tmp_dir
  test "a saturated receipt supervisor reports the job id and preserves the lease", %{
    tmp_dir: dir
  } do
    fill_pool(AB.Process.Receipts, 32)
    tag = make_ref()

    :ok =
      :telemetry.attach(
        tag,
        [:ab, :process, :cleanup_pending],
        &__MODULE__.pending/4,
        {self(), tag}
      )

    on_exit(fn -> :telemetry.detach(tag) end)
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    status = if AB.Platform.os_family() == :windows, do: 0, else: 137

    assert {:next_state, :finished, %{result: {:error, :cancelled}}, _} =
             Worker.handle_event(
               :info,
               {nil, {:exit_status, status}},
               :stopping,
               cleanup_state(lease)
             )

    assert_receive {^tag, "receipt"}
    assert File.read!(lease) == "identity"
  end

  defp cleanup_state(lease) do
    %{
      owner: self(),
      owner_monitor: nil,
      events: [],
      port: nil,
      input: nil,
      socket: nil,
      listener: nil,
      task: nil,
      id: "receipt",
      started: System.monotonic_time(),
      bytes: 0,
      lease: lease,
      registered: true,
      not_launched: false,
      port_exit: false,
      port_status: nil,
      port_monitor: nil,
      native_result: :clean,
      waiter: nil,
      result: {:error, :cancelled},
      spec: nil
    }
  end

  defp finish_port(state, ref) do
    assert {:next_state, :reconciling, %{task: {receipt, :receipt}} = data, _} =
             Worker.handle_event(:info, {:DOWN, ref, :port, nil, :normal}, :stopping, state)

    assert_receive {^receipt, result}, 2_000
    Worker.handle_event(:info, {receipt, result}, :reconciling, data)
  end

  defp connected_sockets do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
    {:ok, peer} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)
    {client, peer}
  end

  defp watch(event) do
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, event], &__MODULE__.pending/4, {self(), tag})
    on_exit(fn -> :telemetry.detach(tag) end)
    tag
  end

  def pending(_, _, %{job_id: id}, {test, tag}), do: send(test, {tag, id})

  defp fill_pool(pool, capacity) do
    tasks =
      for _ <- 1..(capacity - length(Task.Supervisor.children(pool)))//1 do
        assert {:ok, task} =
                 Task.Supervisor.start_child(pool, fn ->
                   receive do
                     :release -> :ok
                   after
                     15_000 -> :ok
                   end
                 end)

        task
      end

    on_exit(fn ->
      for task <- tasks do
        ref = Process.monitor(task)
        send(task, :release)
        assert_receive {:DOWN, ^ref, :process, ^task, _}, 3_000
      end
    end)
  end
end
