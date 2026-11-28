defmodule AB.Process.WorkerLifecycleTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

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

  test "macOS socket teardown errors map to stdin_closed without stopping output" do
    for reason <- [:eprototype, :eshutdown] do
      from = {self(), make_ref()}
      ref = make_ref()
      {input, peer} = connected_sockets()
      :gen_tcp.close(peer)

      state = %{input: input, stdin: :open, task: {ref, {:input, from}}, events: [], waiter: nil}

      assert {:next_state, :running, %{input: nil, task: nil, stdin: :close}, actions} =
               Worker.handle_event(:info, {ref, {:error, reason}}, :running, state)

      assert {:reply, from, {:error, :stdin_closed}} in actions
    end
  end

  @tag :tmp_dir
  test "port exit waits for an in-flight write ack before finishing", %{tmp_dir: dir} do
    from = {self(), make_ref()}
    input_ref = make_ref()
    {input, peer} = connected_sockets()
    lease = Path.join(dir, "lease")
    File.write!(lease, "identity")
    status = if AB.Platform.os_family() == :windows, do: 0, else: 137

    state = %{
      cleanup_state(lease)
      | input: input,
        stdin: :open,
        accepts_input: true,
        armed: false,
        native_result: {:exit, 0},
        task: {input_ref, {:input, from}},
        result: nil
    }

    assert {:next_state, :running, %{port_exit: true, input: ^input} = waiting, []} =
             Worker.handle_event(:info, {nil, {:exit_status, status}}, :running, state)

    assert :ok = :gen_tcp.send(peer, "WRITTEN\n")
    assert {:ok, "WRITTEN\n"} = :gen_tcp.recv(input, 8, 1_000)

    assert {:next_state, :reconciling, data, actions} =
             Worker.handle_event(:info, {input_ref, :ok}, :running, waiting)

    assert %{task: {receipt, :receipt}, result: {:ok, {:exit, 0}}} = data
    assert {:reply, from, :ok} in actions
    assert_receive {^receipt, :ok}, 2_000
    :gen_tcp.close(peer)
  end

  test "output socket is not armed until launch spec completes and INPUT arrives" do
    input_msg = {nil, {:data, {:eol, "INPUT"}}}

    for order <- [:input_first, :spec_first] do
      {output, peer} = connected_sockets()
      {input, input_peer} = connected_sockets()
      waiter = {self(), make_ref()}
      spec_ref = make_ref()

      state = %{
        owner: self(),
        port: nil,
        input: input,
        socket: output,
        stdin: :open,
        spec: "",
        accepts_input: false,
        armed: false,
        task: {spec_ref, :spec},
        waiter: nil,
        events: [],
        port_exit: false,
        native_result: nil,
        deadline: System.monotonic_time(:millisecond) + 5_000
      }

      assert :ok = :gen_tcp.send(peer, "ready\n")

      assert {:next_state, :running, waiting, _} =
               Worker.handle_event({:call, waiter}, {:next, 5_000}, :running, state)

      assert waiting.armed == false
      refute_receive {:tcp, ^output, _}

      {mid, final} =
        case order do
          :input_first ->
            assert {:next_state, :running, mid, _} =
                     Worker.handle_event(:info, input_msg, :running, waiting)

            assert {:next_state, :running, final, _} =
                     Worker.handle_event(:info, {spec_ref, :ok}, :running, mid)

            {mid, final}

          :spec_first ->
            assert {:next_state, :running, mid, _} =
                     Worker.handle_event(:info, {spec_ref, :ok}, :running, waiting)

            assert {:next_state, :running, final, _} =
                     Worker.handle_event(:info, input_msg, :running, mid)

            {mid, final}
        end

      assert mid.armed == false
      assert %{armed: true, spec: nil, task: nil, accepts_input: true} = final
      assert_receive {:tcp, ^output, "ready\n"}, 1_000

      for sock <- [output, peer, input, input_peer], do: :gen_tcp.close(sock)
    end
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
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert {:stop, :guardian_unavailable} =
             Worker.init({"job", {self(), make_ref(), %{guardian: guardian}, deadline}})
  end

  @tag :tmp_dir
  test "worker waits in awaiting_ack until acked or timed out", %{tmp_dir: dir} do
    guardian = start_supervised!({Agent, fn -> nil end})
    token = make_ref()
    :ets.insert(AB.Process.Admissions, {token, 0})
    on_exit(fn -> :ets.delete(AB.Process.Admissions, token) end)

    deadline = System.monotonic_time(:millisecond) + 5_000
    session = %{guardian: guardian, dir: dir, helper: :unused}

    assert {:ok, :awaiting_ack, data, [{{:timeout, :admission}, wait_ms, :expired}]} =
             Worker.init({"00" <> String.duplicate("a", 30), {self(), token, session, deadline}})

    assert wait_ms > 0

    assert :ignore =
             Worker.init({"00" <> String.duplicate("b", 30), {self(), token, session, deadline}})

    assert {:stop, :normal, _} =
             Worker.handle_event({:timeout, :admission}, :expired, :awaiting_ack, data)

    assert {:stop, :normal, _} =
             Worker.handle_event(:info, {:abort_admission, token}, :awaiting_ack, data)

    from = {self(), make_ref()}

    opts = %{
      timeout: 5_000,
      stdin: :close,
      format: :lines,
      max_line_bytes: 1024,
      max_output_bytes: 4096
    }

    expired_data = %{data | admission_deadline: System.monotonic_time(:millisecond) - 1}

    assert {:stop_and_reply, :normal, [{:reply, ^from, {:error, :admission_timeout}}], _} =
             Worker.handle_event(
               {:call, from},
               {:ack_admission, token, {"wire", ""}, opts},
               :awaiting_ack,
               expired_data
             )

    assert {:next_state, :starting, %{spec: {"wire", ""}, opts: ^opts}, actions} =
             Worker.handle_event(
               {:call, from},
               {:ack_admission, token, {"wire", ""}, opts},
               :awaiting_ack,
               data
             )

    assert {:reply, from, :ok} in actions
    assert {:next_event, :internal, :open} in actions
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

  property "generated worker event sequences reply at most once per call and yield one terminal outcome" do
    step_gen =
      StreamData.member_of([
        :next_call,
        :cancel_call,
        :input_call,
        :input_ack_ok,
        :input_ack_closed,
        :output_chunk,
        :output_eof,
        :native_exit,
        :native_clean,
        :port_exit,
        :read_timeout,
        :run_timeout
      ])

    check all(steps <- StreamData.list_of(step_gen, min_length: 1, max_length: 25), max_runs: 120) do
      status = if AB.Platform.os_family() == :windows, do: 0, else: 137
      input_ref = make_ref()
      input_from = {self(), make_ref()}
      job_id = "prop-#{System.unique_integer([:positive])}"
      stop_tag = make_ref()
      test_pid = self()

      :ok =
        :telemetry.attach(
          stop_tag,
          [:ab, :process, :stop],
          &__MODULE__.record_stop/4,
          {test_pid, stop_tag, job_id}
        )

      {socket, peer} = connected_sockets()

      try do
        initial_data =
          Map.merge(cleanup_state(nil), %{
            id: job_id,
            registered: false,
            lease: nil,
            stdin: :open,
            input: nil,
            socket: socket,
            accepts_input: true,
            armed: true,
            task: {input_ref, {:input, input_from}},
            native_result: nil,
            result: nil,
            tail: {:start, ""},
            opts: %{format: :lines, max_line_bytes: 1024, max_output_bytes: 4096}
          })

        env = %{
          phase: :running,
          data: initial_data,
          stopped: false,
          terminal_outcomes: [],
          replies: %{input_from => 0},
          input_ref: input_ref,
          socket: socket,
          port_status: status
        }

        final =
          Enum.reduce(steps, env, fn step, acc ->
            if acc.stopped do
              acc
            else
              apply_lifecycle_step(step, acc)
            end
          end)

        for {_from, count} <- final.replies do
          assert count <= 1
        end

        stop_events = drain_stop_events(stop_tag)
        assert length(final.terminal_outcomes) <= 1
        assert length(stop_events) == length(final.terminal_outcomes)

        # Complete sequences that supply every terminal event must produce exactly one outcome.
        has_complete_normal? =
          :native_exit in steps and :output_eof in steps and :port_exit in steps and
            (:input_ack_ok in steps or :input_ack_closed in steps)

        has_complete_stop? =
          (:cancel_call in steps or :run_timeout in steps) and :port_exit in steps

        if has_complete_normal? or has_complete_stop? do
          assert length(final.terminal_outcomes) == 1
          assert final.phase == :finished or final.stopped
        end

        # A pure normal exit sequence without error triggers where native_exit,
        # output_eof, and input ack all precede port_exit must finish with {:ok, {:exit, 0}}.
        port_exit_idx = Enum.find_index(steps, &(&1 == :port_exit))
        native_exit_idx = Enum.find_index(steps, &(&1 == :native_exit))
        output_eof_idx = Enum.find_index(steps, &(&1 == :output_eof))
        input_ack_idx = Enum.find_index(steps, &(&1 in [:input_ack_ok, :input_ack_closed]))

        pure_normal? =
          has_complete_normal? and
            not Enum.any?(
              [:cancel_call, :run_timeout, :read_timeout, :native_clean],
              &(&1 in steps)
            ) and
            is_integer(port_exit_idx) and
            native_exit_idx < port_exit_idx and
            output_eof_idx < port_exit_idx and
            input_ack_idx < port_exit_idx

        if pure_normal? do
          assert final.terminal_outcomes == [{:ok, {:exit, 0}}]
          assert [%{outcome: :exit, status: 0}] = stop_events
        end

        if final.phase == :finished or final.stopped do
          assert final.data.result != nil
          assert length(stop_events) == 1
        end
      after
        :telemetry.detach(stop_tag)
        :gen_tcp.close(socket)
        :gen_tcp.close(peer)
      end
    end
  end

  defp apply_lifecycle_step(step, acc) do
    {event_type, event_content, acc} =
      case step do
        :next_call ->
          if acc.data.waiter == nil do
            from = {self(), make_ref()}
            {{:call, from}, {:next, 1_000}, put_in(acc.replies[from], 0)}
          else
            {:skip, nil, acc}
          end

        :cancel_call ->
          from = {self(), make_ref()}
          {{:call, from}, :cancel, put_in(acc.replies[from], 0)}

        :input_call ->
          # Avoid real Task.Supervisor calls when task is nil and input is open
          if acc.data.task != nil or acc.data.stdin == :close or acc.phase != :running do
            from = {self(), make_ref()}
            {{:call, from}, {:input, "x"}, put_in(acc.replies[from], 0)}
          else
            {:skip, nil, acc}
          end

        :input_ack_ok ->
          {:info, {acc.input_ref, :ok}, acc}

        :input_ack_closed ->
          {:info, {acc.input_ref, {:error, :closed}}, acc}

        :output_chunk ->
          if acc.data.socket == acc.socket do
            {:info, {:tcp, acc.socket, "line\n"}, acc}
          else
            {:skip, nil, acc}
          end

        :output_eof ->
          if acc.data.socket == acc.socket do
            {:info, {:tcp_closed, acc.socket}, acc}
          else
            {:skip, nil, acc}
          end

        :native_exit ->
          {:info, {nil, {:data, {:eol, "EXIT 0"}}}, acc}

        :native_clean ->
          {:info, {nil, {:data, {:eol, "CLEAN"}}}, acc}

        :port_exit ->
          {:info, {nil, {:exit_status, acc.port_status}}, acc}

        :read_timeout ->
          {{:timeout, :read}, :expired, acc}

        :run_timeout ->
          {{:timeout, :run}, :expired, acc}
      end

    if event_type == :skip do
      acc
    else
      res = Worker.handle_event(event_type, event_content, acc.phase, acc.data)
      record_transition(res, acc)
    end
  end

  defp record_transition(result, acc) do
    {next_phase, next_data, actions, stopped?} =
      case result do
        {:next_state, phase, data} -> {phase, data, [], false}
        {:next_state, phase, data, actions} -> {phase, data, List.wrap(actions), false}
        {:keep_state, data} -> {acc.phase, data, [], false}
        {:keep_state, data, actions} -> {acc.phase, data, List.wrap(actions), false}
        {:keep_state_and_data, actions} -> {acc.phase, acc.data, List.wrap(actions), false}
        :keep_state_and_data -> {acc.phase, acc.data, [], false}
        {:stop_and_reply, :normal, actions, data} -> {:finished, data, List.wrap(actions), true}
        {:stop, :normal, data} -> {:finished, data, [], true}
      end

    replies =
      Enum.reduce(actions, acc.replies, fn
        {:reply, from, _reply}, map -> Map.update(map, from, 1, &(&1 + 1))
        _, map -> map
      end)

    entered_finished? = acc.phase != :finished and (next_phase == :finished or stopped?)

    terminal_outcomes =
      if entered_finished? do
        [next_data.result | acc.terminal_outcomes]
      else
        acc.terminal_outcomes
      end

    %{
      acc
      | phase: next_phase,
        data: next_data,
        stopped: stopped?,
        replies: replies,
        terminal_outcomes: terminal_outcomes
    }
  end

  defp cleanup_state(lease) do
    %{
      owner: self(),
      owner_monitor: nil,
      guardian: AB.Process.Guardian,
      events: [],
      port: nil,
      input: nil,
      stdin: :close,
      accepts_input: false,
      armed: false,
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

  def record_stop(_, _, %{job_id: id} = meta, {pid, tag, expected_id}) do
    if id == expected_id, do: send(pid, {tag, meta})
  end

  defp drain_stop_events(tag, acc \\ []) do
    receive do
      {^tag, meta} -> drain_stop_events(tag, [meta | acc])
    after
      0 -> Enum.reverse(acc)
    end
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
