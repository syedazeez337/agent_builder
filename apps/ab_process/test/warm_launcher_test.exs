if AB.Platform.os_family() == :windows do
  defmodule AB.Process.WarmLauncherTest do
    use ExUnit.Case, async: false

    alias AB.Platform.Executable
    alias AB.Process, as: Runner
    alias AB.Process.{Guardian, Launcher, TestFixture, Transport, WarmProtocol}

    @moduletag :native_process
    @moduletag :tmp_dir
    @moduletag timeout: 120_000

    setup %{tmp_dir: root} do
      checkpoints = Path.join(root, "checkpoints")
      File.mkdir_p!(checkpoints)

      TestFixture.configure_process_app(
        state_dir: Path.join(root, "ledger"),
        windows_backend: :warm,
        windows_test_dir: checkpoints
      )

      %{checkpoints: checkpoints}
    end

    test "start waits for the creation probe", %{tmp_dir: root, checkpoints: checkpoints} do
      File.write!(hold(checkpoints, "launcher", "probe"), "")
      TestFixture.restart_process_app(state_dir: Path.join(root, "probe-ledger"))
      entered(checkpoints, "launcher", "probe")
      assert {:ok, _} = Guardian.session()

      pool = start_supervised!({Task.Supervisor, max_children: 1})
      starter = Task.Supervisor.async_nolink(pool, &assert_quiet/0)
      assert nil == Task.yield(starter, 150)
      File.rm!(hold(checkpoints, "launcher", "probe"))
      assert {:ok, {:ok, {:exit, 0}}} = Task.yield(starter, 15_000)
      assert %{warm: _} = session()
    end

    test "a worker killed before publication never dispatches", %{tmp_dir: root} do
      %{dir: dir, warm: warm} = session()
      tag = pause_beam(:start)
      sentinel = Path.join(root, "unlaunched")
      assert {:ok, worker} = Runner.start(marker(sentinel))
      assert_receive {^tag, ^worker, id}, 10_000
      kill(worker)
      refute File.exists?(Transport.lease_path(dir, id))
      refute File.exists?(sentinel)
      assert :sys.get_state(warm.controller, 2_000).jobs == %{}
    end

    test "controller loss after intent fences the generation before new admission",
         %{tmp_dir: root, checkpoints: dir} do
      %{dir: ledger, warm: old} = session()
      tag = pause_native(dir, "before_create")
      sentinel = Path.join(root, "unlaunched")
      assert {:ok, worker} = Runner.start(marker(sentinel))
      id = registered(tag, worker)
      entered(dir, id, "before_create")
      assert File.exists?(Transport.lease_path(ledger, id))
      refute File.exists?(sentinel)
      kill(old.controller)

      %{warm: new} = replacement(old)
      stale = %{old | controller: new.controller}

      assert {:error, :launcher_unavailable} =
               Launcher.launch(
                 stale,
                 self(),
                 id,
                 {Transport.id(), Transport.id()},
                 1,
                 System.monotonic_time(:millisecond) + 2_000
               )

      :telemetry.detach(tag)
      assert_quiet()
      refute File.exists?(sentinel)
    end

    test "a stalled creation cannot launch after its monotonic deadline",
         %{tmp_dir: root, checkpoints: dir} do
      %{warm: warm} = session()
      tag = pause_native(dir, "before_create")
      sentinel = Path.join(root, "unlaunched")
      assert {:ok, worker} = Runner.start(marker(sentinel), timeout: 2_500)
      id = registered(tag, worker)
      entered(dir, id, "before_create")
      :ok = :sys.suspend(worker, 2_000)

      try do
        refute_receive :unused, 2_600
        File.rm!(hold(dir, id, "before_create"))
        eventually(fn -> not Map.has_key?(:sys.get_state(warm.controller, 2_000).jobs, id) end)
      after
        :sys.resume(worker, 2_000)
      end

      assert {:error, :timeout} = Runner.next(worker, 12_000)
      refute File.exists?(sentinel)
    end

    test "hard helper loss across the child publication gap reaps every armed tree",
         %{checkpoints: dir} do
      %{dir: ledger, warm: old} = session()
      tag = pause_native(dir, "before_child")
      {head, sockets} = start_tree("a")
      {sibling, other} = start_tree("b")

      for job <- [head, sibling] do
        id = registered(tag, job)
        entered(dir, id, "before_child")
        refute File.exists?(Transport.lease_path(ledger, id) <> ".child")
      end

      TestFixture.die(native_pid(old.controller))
      Enum.each(sockets ++ other, &TestFixture.dead/1)
      assert %{warm: _} = replacement(old)
      :telemetry.detach(tag)
      assert_quiet()
    end

    test "owner and worker loss only cancel their own jobs" do
      %{warm: warm} = session()
      {_sibling, sibling_sockets} = start_tree("sibling")
      {worker, sockets} = start_tree("worker")
      kill(worker)
      Enum.each(sockets, &TestFixture.dead/1)

      {listener, number} = TestFixture.listen()
      pool = start_supervised!({Task.Supervisor, max_children: 1})
      test = self()

      {:ok, owner} =
        Task.Supervisor.start_child(pool, fn ->
          {:ok, job} = Runner.start(TestFixture.elixir(TestFixture.tree(number)), timeout: 60_000)
          send(test, {:started, job})

          receive do
            :finished -> :ok
          after
            60_000 -> :ok
          end
        end)

      assert_receive {:started, _}, 15_000
      owned = connections(listener, ["child", "grandchild"])
      kill(owner)
      Enum.each(owned, &TestFixture.dead/1)
      Enum.each(sibling_sockets, &alive/1)
      assert Process.whereis(Launcher) == warm.controller
      assert_quiet()
    end

    test "native guardian loss fences its helper before a replacement admits work" do
      %{guardian: guardian, warm: old} = session()
      {_job, sockets} = start_tree("guardian")
      TestFixture.die(native_pid(guardian))
      Enum.each(sockets, &TestFixture.dead/1)
      refute replacement(old).guardian == guardian
      assert_quiet()
    end

    test "the guardian reaps a wedged control loop with the controller suspended",
         %{checkpoints: dir} do
      %{guardian: guardian, warm: old} = session()
      {_job, sockets} = start_tree("watchdog")
      File.write!(hold(dir, "launcher", "control"), "")
      entered(dir, "launcher", "control")
      :ok = :sys.suspend(old.controller, 2_000)

      try do
        Enum.each(sockets, &TestFixture.dead/1)
        assert Process.whereis(Guardian) == guardian
      after
        File.rm!(hold(dir, "launcher", "control"))
        :sys.resume(old.controller, 2_000)
      end

      replacement(old)
      assert_quiet()
    end

    test "losing the terminal reply after a receipt never replays the target",
         %{tmp_dir: root, checkpoints: dir} do
      %{dir: ledger, warm: old} = session()
      tag = pause_native(dir, "before_done")
      sentinel = Path.join(root, "once")
      assert {:ok, worker} = Runner.start(marker(sentinel))
      id = registered(tag, worker)
      entered(dir, id, "before_done")
      lease = Transport.lease_path(ledger, id)
      refute File.exists?(lease <> ".done")
      :ok = :sys.suspend(old.controller, 2_000)
      File.rm!(hold(dir, id, "before_done"))
      eventually(fn -> File.exists?(lease <> ".done") end)
      kill(old.controller)
      replacement(old)
      :telemetry.detach(tag)
      assert_quiet()
      assert File.read!(sentinel) == "x"
    end

    test "helper loss before the receipt leaves evidence and never replays the target",
         %{tmp_dir: root, checkpoints: dir} do
      %{dir: ledger, warm: old} = session()
      tag = pause_native(dir, "before_done")
      sentinel = Path.join(root, "once")
      assert {:ok, worker} = Runner.start(marker(sentinel))
      id = registered(tag, worker)
      entered(dir, id, "before_done")
      lease = Transport.lease_path(ledger, id)
      assert File.exists?(lease <> ".child")
      refute File.exists?(lease <> ".done")

      TestFixture.die(native_pid(old.controller))
      replacement(old)
      :telemetry.detach(tag)
      assert_quiet()
      assert File.read!(sentinel) == "x"
    end

    test "intent, child and receipt write failures stay job-local",
         %{tmp_dir: root, checkpoints: checkpoints} do
      %{dir: dir, warm: warm} = session()
      {_sibling, sockets} = start_tree("sibling")
      tag = pause_beam(:start)
      sentinel = Path.join(root, "unlaunched")
      assert {:ok, worker} = Runner.start(marker(sentinel))
      assert_receive {^tag, ^worker, id}, 10_000
      path = Transport.lease_path(dir, id)
      File.mkdir_p!(path)
      send(worker, :continue_test)
      assert {:error, :state_unwritable} = Runner.next(worker, 12_000)
      refute File.exists?(sentinel)
      File.rmdir!(path)
      :telemetry.detach(tag)

      for {suffix, stage} <- [{".child", "before_child"}, {".done", "before_done"}],
          fault <- [:denied, :disk_full] do
        tag = pause_beam(:register)
        assert {:ok, job} = Runner.start(quiet())
        assert_receive {^tag, registration, id}, 10_000
        lease = Transport.lease_path(dir, id)
        fault_path = Path.join(checkpoints, "#{id}.#{stage}.disk_full")

        case fault do
          :denied -> File.mkdir!(lease <> suffix)
          :disk_full -> File.write!(fault_path, "")
        end

        send(registration, :continue_test)
        assert {:error, :helper_failed} = Runner.next(job, 15_000)
        assert File.exists?(lease)

        case fault do
          :denied -> File.rmdir!(lease <> suffix)
          :disk_full -> File.rm!(fault_path)
        end

        :telemetry.detach(tag)
      end

      Enum.each(sockets, &alive/1)
      assert Process.whereis(Launcher) == warm.controller
      assert_quiet()
    end

    test "mismatched and unknown leases stay for inspection without killing a bystander" do
      %{dir: dir, guardian: guardian, warm: warm} = session()
      {_sibling, sockets} = start_tree("bystander")

      [pid, _ticks, command] =
        warm.identity |> IO.iodata_to_binary() |> String.split("\n", trim: true)

      for format <- [:mismatched, :unknown] do
        id = Transport.id()
        lease = Transport.lease_path(dir, id)
        File.mkdir_p!(Path.dirname(lease))

        record =
          case format do
            :mismatched -> "warm-v1\n#{warm.generation}\n#{id}\n#{pid}\n1\n#{command}\n"
            :unknown -> "warm-v9\n#{warm.generation}\n#{id}\n"
          end

        File.write!(lease, record)
        assert {:error, _} = Guardian.reap_lease(id, 5_000, guardian)
        assert File.exists?(lease)
      end

      Enum.each(sockets, &alive/1)
      assert_quiet()
    end

    test "a runspace stalled in descendant cleanup leaves stdin and cancellation responsive at capacity",
         %{checkpoints: dir} do
      session()
      tag = pause_native(dir, "cleanup")
      {stalled, [parent, _descendant]} = start_tree("stalled")
      id = registered(tag, stalled)
      :telemetry.detach(tag)

      launch = cmd(["/d", "/c", "echo READY & more"])

      siblings =
        Enum.map(1..31, fn _ ->
          assert {:ok, job} = Runner.start(launch, stdin: :open, timeout: 60_000)
          assert {:ok, {:line, "READY"}} = Runner.next(job, 15_000)
          job
        end)

      assert {:error, :overloaded} = Runner.start(quiet())
      assert :ok = :gen_tcp.send(parent, "exit\n")
      entered(dir, id, "cleanup")

      try do
        [writer, cancelled | _] = siblings
        write_start = System.monotonic_time(:millisecond)
        assert :ok = Runner.write(writer, "payload\r\n")
        assert System.monotonic_time(:millisecond) - write_start < 2_000
        assert :ok = Runner.cancel(cancelled)
        assert {:error, :cancelled} = Runner.next(cancelled, 9_000)
      after
        File.rm!(hold(dir, id, "cleanup"))
      end

      for sibling <- siblings, Process.alive?(sibling), do: Runner.cancel(sibling)
      assert {:ok, {:exit, 0}} = Runner.next(stalled, 15_000)
    end

    test "a lease locked without delete sharing retries and spares siblings",
         %{tmp_dir: root, checkpoints: dir} do
      %{dir: ledger, warm: warm} = session()
      {_other, sockets} = start_tree("sibling")
      tag = pause_native(dir, "before_done")
      assert {:ok, job} = Runner.start(quiet())
      id = registered(tag, job)
      entered(dir, id, "before_done")
      lease = Transport.lease_path(ledger, id)
      {:ok, {program, _, _}} = Transport.helper_config()
      {:ok, powershell} = Executable.resolve(program)

      script = Path.join(root, "lock.ps1")

      File.write!(script, """
      param($path)
      $file = [IO.File]::Open($path, 'Open', 'Read', 'Read')
      try {
          [Console]::Write('locked' + [char]10)
          [void][Console]::In.ReadLine()
      } finally { $file.Dispose() }
      """)

      {:ok, launch} =
        Executable.prepare(
          powershell,
          ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, lease],
          ""
        )

      locker = TestFixture.port(launch, [{:line, 128}])

      try do
        assert_receive {^locker, {:data, {:eol, "locked"}}}, 10_000
        File.rm!(hold(dir, id, "before_done"))
        assert {:ok, {:exit, 0}} = Runner.next(job, 15_000)
        assert File.exists?(lease)
        Enum.each(sockets, &alive/1)
        assert Process.whereis(Launcher) == warm.controller
        assert Port.command(locker, "release\n")
        assert_receive {^locker, {:exit_status, 0}}, 5_000
        eventually(fn -> not File.exists?(lease) end)
      after
        if Port.info(locker), do: Port.close(locker)
      end
    end

    test "duplicate native control sequence is rejected without replay", %{tmp_dir: root} do
      %{warm: old} = session()
      sentinel = Path.join(root, "once")
      assert {:ok, job} = Runner.start(marker(sentinel))
      assert {:ok, {:exit, 0}} = Runner.next(job, 15_000)
      %{port: port} = :sys.get_state(old.controller, 2_000)
      assert Port.command(port, WarmProtocol.command(old.generation, 1, "PROBE"))
      replacement(old)
      assert File.read!(sentinel) == "x"
      assert_quiet()
    end

    test "an oversized control line closes its generation before it can launch a target" do
      %{warm: old} = session()
      %{port: port} = :sys.get_state(old.controller, 2_000)
      assert Port.command(port, String.duplicate("x", 193))
      replacement(old)
      assert_quiet()
    end

    test "boot fences the wedged helper of a hard-killed BEAM before READY", %{tmp_dir: root} do
      {listener, number} = TestFixture.listen()
      paths = Enum.map(:code.get_path(), &Path.expand(List.to_string(&1)))
      tree = TestFixture.elixir(TestFixture.tree(number))
      checkpoint_dir = Path.join(root, "node-checkpoints")
      node_ledger = Path.join(root, "node-ledger")
      File.mkdir_p!(checkpoint_dir)

      node =
        TestFixture.elixir_file(
          Path.join(root, "node.exs"),
          """
          Enum.each(#{inspect(paths, limit: :infinity)}, &Code.append_path/1)
          Application.put_env(:ab_process, :windows_backend, :warm)
          Application.put_env(:ab_process, :windows_test_dir, #{inspect(checkpoint_dir)})
          {:ok, _} = Application.ensure_all_started(:ab_process)
          {:ok, session} = AB.Process.Guardian.session()
          {:ok, %{warm: _}} = AB.Process.Launcher.session(session)
          {:ok, _job} = AB.Process.start(#{inspect(tree, limit: :infinity)}, timeout: 60_000)
          #{TestFixture.heartbeat(number, "beam")}
          """
        )

      outer =
        TestFixture.port(
          %{node | env: [{"AB_PROCESS_STATE_DIR", node_ledger}]},
          [:stderr_to_stdout]
        )

      try do
        roles = ["beam", "child", "grandchild"]

        connected =
          Map.new(roles, fn _ ->
            {role, pid, socket} = TestFixture.accept(listener, roles)
            {role, {pid, socket}}
          end)

        {pid, _} = connected["beam"]
        File.write!(hold(checkpoint_dir, "guardian", "control"), "")
        File.write!(hold(checkpoint_dir, "launcher", "control"), "")
        entered(checkpoint_dir, "guardian", "control")
        entered(checkpoint_dir, "launcher", "control")
        TestFixture.die(pid)
        TestFixture.restart_process_app(state_dir: node_ledger)
        assert {:ok, _} = Guardian.session()
        Enum.each(connected, fn {_, {_, socket}} -> TestFixture.dead(socket) end)
        assert %{warm: _} = session()
        assert_quiet()
      after
        if Port.info(outer), do: Port.close(outer)
      end
    end

    defp session do
      assert {:ok, session} = Guardian.session()
      assert {:ok, %{warm: _} = session} = Launcher.session(session)
      session
    end

    defp replacement(old) do
      eventually(
        fn ->
          with {:ok, guardian} <- Guardian.session(),
               {:ok, %{warm: %{generation: gen}} = session} <- Launcher.session(guardian),
               true <- gen != old.generation do
            session
          else
            _ -> nil
          end
        end,
        25_000
      )
    end

    defp native_pid(server) do
      %{port: port} = :sys.get_state(server, 2_000)
      {:os_pid, pid} = Port.info(port, :os_pid)
      pid
    end

    defp kill(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    end

    defp marker(path), do: TestFixture.elixir("File.write!(#{inspect(path)}, \"x\", [:append])")

    defp quiet, do: cmd(["/d", "/c", "exit", "0"])

    defp cmd(args) do
      system = System.fetch_env!("SystemRoot")
      {:ok, exe} = Executable.resolve(Path.join(system, "System32/cmd.exe"))
      {:ok, launch} = Executable.prepare(exe, args, "")
      launch
    end

    defp assert_quiet do
      assert {:ok, job} = Runner.start(quiet())
      assert {:ok, {:exit, 0}} = Runner.next(job, 15_000)
    end

    defp start_tree(prefix) do
      {listener, number} = TestFixture.listen()
      roles = [prefix <> "-child", prefix <> "-grandchild"]
      [child, grandchild] = roles
      launch = TestFixture.elixir(TestFixture.tree(number, child, grandchild))
      assert {:ok, worker} = Runner.start(launch, timeout: 65_000, stdin: :open)
      {worker, connections(listener, roles)}
    end

    defp connections(listener, roles) do
      connected =
        Map.new(roles, fn _ ->
          {role, _, socket} = TestFixture.accept(listener, roles)
          {role, socket}
        end)

      Enum.map(roles, &Map.fetch!(connected, &1))
    end

    defp alive(socket) do
      assert :ok = :gen_tcp.send(socket, "probe\n")
      assert {:ok, "alive\n"} = :gen_tcp.recv(socket, 0, 4_000)
    end

    defp pause_native(dir, stage) do
      tag = make_ref()
      test = self()

      attach(tag, :register, fn _, _, meta, _ ->
        File.write!(hold(dir, meta.job_id, stage), "")
        send(test, {tag, meta.worker, meta.job_id})
      end)
    end

    defp pause_beam(event) do
      tag = make_ref()
      test = self()

      attach(tag, event, fn _, _, meta, _ ->
        send(test, {tag, self(), meta.job_id})

        receive do
          :continue_test -> :ok
        after
          5_000 -> :ok
        end
      end)
    end

    defp registered(tag, worker) do
      assert_receive {^tag, ^worker, id}, 12_000
      id
    end

    defp attach(tag, event, handler) do
      :ok = :telemetry.attach(tag, [:ab, :process, event], handler, nil)
      on_exit(fn -> :telemetry.detach(tag) end)
      tag
    end

    defp hold(dir, id, stage), do: Path.join(dir, "#{id}.#{stage}.hold")

    defp entered(dir, id, stage) do
      eventually(fn -> File.exists?(Path.join(dir, "#{id}.#{stage}.entered")) end)
    end

    defp eventually(fun, timeout \\ 12_000),
      do: until(fun, System.monotonic_time(:millisecond) + timeout)

    defp until(fun, deadline) do
      case fun.() do
        false_or_nil when false_or_nil in [false, nil] ->
          assert System.monotonic_time(:millisecond) < deadline, "condition did not settle"

          receive do
          after
            25 -> until(fun, deadline)
          end

        result ->
          result
      end
    end
  end
end
