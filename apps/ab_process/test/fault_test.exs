defmodule AB.Process.FaultTest do
  use ExUnit.Case, async: false

  alias AB.Platform.Executable
  alias AB.Process, as: Runner
  alias AB.Process.{Admissions, Guardian, TestFixture, Transport, Worker}

  @moduletag :native_process
  @moduletag timeout: 100_000

  setup do
    prev_daemon = Application.get_env(:ab_process, :win_daemon_enabled, true)
    prev_pool = Application.get_env(:ab_process, :warm_pool_enabled, true)
    Application.put_env(:ab_process, :win_daemon_enabled, false)
    Application.put_env(:ab_process, :warm_pool_enabled, false)

    on_exit(fn ->
      Application.put_env(:ab_process, :win_daemon_enabled, prev_daemon)
      Application.put_env(:ab_process, :warm_pool_enabled, prev_pool)
    end)

    :ok
  end

  @tag :tmp_dir
  test "a hard kill of a separate BEAM reaps its child and grandchild", %{tmp_dir: root} do
    {listener, number} = TestFixture.listen()
    paths = Enum.map(:code.get_path(), &Path.expand(List.to_string(&1)))

    grandchild =
      TestFixture.elixir_file(
        Path.join(root, "grandchild.exs"),
        TestFixture.heartbeat(number, "grandchild")
      )

    child =
      TestFixture.elixir_file(
        Path.join(root, "child.exs"),
        TestFixture.child_code(grandchild) <> TestFixture.heartbeat(number, "child")
      )

    node =
      TestFixture.elixir_file(
        Path.join(root, "node.exs"),
        """
        Enum.each(#{inspect(paths, limit: :infinity)}, &Code.append_path/1)
        {:ok, _} = Application.ensure_all_started(:ab_process)
        {:ok, job} = AB.Process.start(#{inspect_launch(child)}, timeout: 60_000)
        #{TestFixture.heartbeat(number, "beam")}
        AB.Process.cancel(job)
        """
      )

    outer = TestFixture.port(%{node | env: [{"AB_PROCESS_STATE_DIR", root}]}, [:stderr_to_stdout])

    try do
      connections = connections(listener, ["beam", "child", "grandchild"])
      {pid, beam} = connections["beam"]
      TestFixture.die(pid)
      TestFixture.dead(beam)
      TestFixture.dead(elem(connections["child"], 1))
      TestFixture.dead(elem(connections["grandchild"], 1))
    after
      if Port.info(outer), do: Port.close(outer)
    end
  end

  @tag :tmp_dir
  test "guardian loss shuts down existing jobs and a replacement accepts work", %{tmp_dir: root} do
    use_state_dir(root)
    {listener, number} = TestFixture.listen()
    job = start_tree(number)
    connections = connections(listener, ["child", "grandchild"])
    old = Process.whereis(Guardian)
    state = :sys.get_state(old, 2_000)
    guardian = Process.monitor(old)
    job_monitor = Process.monitor(job)
    {:os_pid, pid} = Port.info(state.port, :os_pid)

    ready = watch_guardians()
    TestFixture.die(pid)
    assert_receive {:DOWN, ^guardian, :process, ^old, _}, 15_000
    assert_receive {:DOWN, ^job_monitor, :process, ^job, _}, 15_000
    TestFixture.dead(elem(connections["child"], 1))
    TestFixture.dead(elem(connections["grandchild"], 1))
    replacement = wait_guardian(ready, old)
    assert {:ok, %{dir: replacement_dir}} = Guardian.session(replacement)
    refute replacement_dir == state.dir
    refute File.exists?(state.dir)
    assert {:ok, fresh_job} = Runner.start(TestFixture.elixir("IO.puts(42)"))
    assert Runner.next(fresh_job, 12_000) == {:ok, {:line, "42"}}
    assert Runner.next(fresh_job, 12_000) == {:ok, {:exit, 0}}
  end

  @tag :tmp_dir
  test "a worker killed between native spawn and lease publication never launches the workload",
       %{tmp_dir: root} do
    target = Path.join(root, "launched")
    parent = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ab, :process, :register],
        &__MODULE__.pause_registration/4,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    launch = TestFixture.elixir("File.write!(#{inspect(target)}, \"executed\")")
    assert {:ok, job} = Runner.start(launch)
    assert_receive {:before_intent, registration, ^job, id}, 12_000
    ref = Process.monitor(job)
    reg_ref = Process.monitor(registration)
    Process.exit(job, :kill)
    assert_receive {:DOWN, ^ref, :process, ^job, :killed}, 2_000
    send(registration, :resume)
    assert_receive {:DOWN, ^reg_ref, :process, ^registration, _}, 5_000
    refute File.exists?(target)
    {:ok, %{dir: dir}} = Guardian.session()
    refute File.exists?(Transport.lease_path(dir, id))
  end

  test "a killed worker reaps a child and grandchild that ignore stdin EOF" do
    {listener, number} = TestFixture.listen()
    job = start_tree(number)
    children = connections(listener, ["child", "grandchild"])
    guardian = Process.whereis(Guardian)
    monitor = Process.monitor(job)

    Process.exit(job, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^job, :killed}, 2_000
    for {_, {_, socket}} <- children, do: TestFixture.dead(socket)
    assert Process.whereis(Guardian) == guardian
  end

  if AB.Platform.os_family() == :windows do
    test "resetting output before signalling stop still reaps the tree" do
      {listener, number} = TestFixture.listen()

      launch =
        TestFixture.elixir("""
        #{TestFixture.child_code(TestFixture.elixir(TestFixture.heartbeat(number, "grandchild")))}
        {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{number}, [:binary, active: false, packet: :line], 10_000)
        :ok = :gen_tcp.send(s, ["child ", System.pid(), "\\n"])
        {:ok, "write\\n"} = :gen_tcp.recv(s, 0, 30_000)
        IO.binwrite(:binary.copy("x", 8_000_000))
        :gen_tcp.recv(s, 0, 30_000)
        """)

      tag = make_ref()

      :ok =
        :telemetry.attach(
          tag,
          [:ab, :process, :receipt],
          &__MODULE__.receipt_event/4,
          {self(), tag}
        )

      on_exit(fn -> :telemetry.detach(tag) end)
      {:ok, job} = Runner.start(launch, timeout: 40_000)
      children = connections(listener, ["child", "grandchild"])
      {:running, %{socket: output, id: id}} = :sys.get_state(job, 2_000)
      # A reset makes the next helper write fail before the runner has sent a stop.
      assert :ok = :inet.setopts(output, linger: {true, 0})
      :gen_tcp.close(output)
      assert :ok = :gen_tcp.send(elem(children["child"], 1), "write\n")
      for {_, {_, socket}} <- children, do: TestFixture.dead(socket)
      assert {:error, error} = Runner.next(job, 12_000)
      assert error in [:helper_failed, :transport_failed]
      assert_receive {^tag, ^id}, 4_000
    end
  end

  @tag :tmp_dir
  test "twenty owners dying under load leave no lease files", %{tmp_dir: root} do
    use_state_dir(root)
    {:ok, %{dir: dir}} = Guardian.session()
    pool = start_supervised!(Task.Supervisor)

    for first <- [1, 6, 11, 16] do
      {listener, number} = TestFixture.listen()
      roles = Enum.map(first..(first + 4), &"owner#{&1}")

      owners =
        Enum.map(roles, fn role ->
          launch = TestFixture.elixir(TestFixture.heartbeat(number, role))
          start_owner(pool, role, launch)
        end)

      sockets = connections(listener, roles)
      jobs = Enum.map(owners, &owner_job/1)

      for {owner, job, _ref} <- jobs do
        assert Runner.next(job, 0) == {:error, :not_owner}
        Process.exit(owner.pid, :kill)
      end

      for {_, job, ref} <- jobs,
          do: assert_receive({:DOWN, ^ref, :process, ^job, :normal}, 12_000)

      for {_, {_, socket}} <- sockets, do: TestFixture.dead(socket)
      assert File.ls!(dir) == ["owner"]
      :gen_tcp.close(listener)
    end
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "repeated worker, owner and guardian kills leave no running trees or stale sessions", %{
    tmp_dir: root
  } do
    use_state_dir(root)
    pool = start_supervised!(Task.Supervisor)
    random = :rand.seed_s(:exsss, {23, 11, 2})

    Enum.reduce(1..3, random, fn round, seed ->
      {listener, number} = TestFixture.listen()

      owners =
        for n <- 1..4 do
          role = "#{round}-#{n}"

          launch =
            TestFixture.elixir(TestFixture.tree(number, "child-#{role}", "grandchild-#{role}"))

          start_owner(pool, role, launch)
        end

      roles = for {role, _} <- owners, kind <- ["child", "grandchild"], do: "#{kind}-#{role}"
      sockets = connections(listener, roles)
      jobs = Enum.map(owners, &owner_job/1)
      {choice, seed} = :rand.uniform_s(length(jobs), seed)
      {{_, dead_worker, _}, remaining} = List.pop_at(jobs, choice - 1)
      {choice, seed} = :rand.uniform_s(length(remaining), seed)
      {dead_owner, _, _} = Enum.at(remaining, choice - 1)

      {:ok, %{guardian: guardian, dir: old}} = Guardian.session()
      {:os_pid, pid} = Port.info(:sys.get_state(guardian, 2_000).port, :os_pid)
      ready = watch_guardians()
      Process.exit(dead_worker, :kill)
      Process.exit(dead_owner.pid, :kill)
      TestFixture.die(pid)

      for {owner, job, ref} <- jobs do
        assert_receive {:DOWN, ^ref, :process, ^job, _}, 15_000
        send(owner.pid, :finish)
      end

      for {_, {_, socket}} <- sockets, do: TestFixture.dead(socket)
      :gen_tcp.close(listener)
      replacement = wait_guardian(ready, guardian)
      assert {:ok, %{dir: current}} = Guardian.session(replacement)
      refute File.exists?(old)
      assert File.ls!(root) == [Path.basename(current)]
      assert File.ls!(current) == ["owner"]
      seed
    end)

    # Keep the BEAM guardian from opening another session before checking disk.
    guardian = Process.whereis(Guardian)
    assert :ok = :sys.suspend(guardian, 2_000)

    try do
      port = :sys.get_state(guardian, 2_000).port
      ref = Port.monitor(port)
      assert Port.command(port, "stop\n")
      assert_receive {:DOWN, ^ref, :port, ^port, _}, 12_000
      assert File.ls!(root) == []
    after
      :sys.resume(guardian, 2_000)
    end
  end

  test "a late registration closes both sockets and removes the unlaunched lease" do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ab, :process, :register],
        &__MODULE__.pause_registration/4,
        self()
      )

    receipt = make_ref()

    :ok =
      :telemetry.attach(
        receipt,
        [:ab, :process, :receipt],
        &__MODULE__.receipt_event/4,
        {self(), receipt}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    on_exit(fn -> :telemetry.detach(receipt) end)
    {:ok, job} = Runner.start(TestFixture.elixir("System.halt(99)"))
    assert_receive {:before_intent, registration, ^job, id}, 12_000
    {:ok, %{dir: dir}} = Guardian.session()
    lease = Transport.lease_path(dir, id)

    try do
      assert Runner.cancel(job) == :ok
      assert {:stopping, _} = :sys.get_state(job, 2_000)
    after
      send(registration, :resume)
    end

    assert Runner.next(job, 12_000) == {:error, :cancelled}
    assert_receive {^receipt, ^id}, 15_000
    refute_receive {^receipt, ^id}
    refute File.exists?(lease)
  end

  test "the boot reaper kills a verified wrapper and holds mismatched identities" do
    {:ok, session} = Guardian.session()
    old = Process.whereis(Guardian)
    {:os_pid, pid} = Port.info(:sys.get_state(old, 2_000).port, :os_pid)
    {verified_port, verified_socket, verified_lease} = register_without_launch(session)
    {wrong_start_port, wrong_start_socket, wrong_start_lease} = register_without_launch(session)

    {wrong_command_port, wrong_command_socket, wrong_command_lease} =
      register_without_launch(session)

    try do
      File.write!(verified_lease <> ".done", "cle")
      change_lease(wrong_start_lease, fn [pid, _, command] -> [pid, "wrong", command] end)

      change_lease(wrong_command_lease, fn [pid, start, command] ->
        [pid, start, "other " <> command]
      end)

      ready = watch_guardians()
      TestFixture.die(pid)

      assert {:ok, replacement} = Guardian.session(wait_guardian(ready, old))
      assert replacement.dir != session.dir
      assert_receive {^verified_port, {:exit_status, _}}, 3_000

      for socket <- Tuple.to_list(verified_socket), do: TestFixture.dead(socket)
      refute File.exists?(verified_lease)
      refute File.exists?(verified_lease <> ".done")
      assert Port.info(wrong_start_port)
      assert Port.info(wrong_command_port)
      assert File.exists?(wrong_start_lease)
      assert File.exists?(wrong_command_lease)
    after
      for sockets <- [verified_socket, wrong_start_socket, wrong_command_socket],
          socket <- Tuple.to_list(sockets),
          do: :gen_tcp.close(socket)

      for port <- [verified_port, wrong_start_port, wrong_command_port],
          Port.info(port),
          do: Port.close(port)

      File.rm(wrong_start_lease)
      File.rm(wrong_command_lease)
    end
  end

  if AB.Platform.os_family() == :linux do
    test "Linux birth records use boot-relative ticks rather than a wall-clock date" do
      {:ok, session} = Guardian.session()
      {port, sockets, lease} = register_without_launch(session)

      try do
        [_, started, _] = lease |> File.read!() |> String.split("\n", trim: true)
        boot = File.read!("/proc/sys/kernel/random/boot_id") |> String.trim()
        assert [^boot, ticks] = String.split(started, ":")
        assert {value, ""} = Integer.parse(ticks)
        assert value > 0
      after
        for socket <- Tuple.to_list(sockets), do: :gen_tcp.close(socket)
        if Port.info(port), do: Port.close(port)
        File.rm(lease)
      end
    end
  end

  if AB.Platform.os_family() != :windows do
    @tag :tmp_dir
    test "a cancelled job reaps a child in a new process group while its parent is alive", %{
      tmp_dir: root
    } do
      {listener, number} = TestFixture.listen()
      child = TestFixture.elixir(TestFixture.heartbeat(number, "repgid"))
      script = Path.join(root, "new-pgid.sh")
      File.write!(script, "set -m\n\"$@\" </dev/null >/dev/null 2>&1 &\nwait \"$!\"\n")
      {:ok, bash} = Executable.resolve("bash")
      {:ok, launch} = Executable.prepare(bash, [script, child.executable | child.args], "")
      assert {:ok, job} = Runner.start(launch, timeout: 50_000)
      {"repgid", _pid, socket} = TestFixture.accept(listener, ["repgid"])
      assert :ok = Runner.cancel(job)
      assert Runner.next(job, 16_000) == {:error, :cancelled}
      TestFixture.dead(socket)
    end

    @tag :tmp_dir
    test "a failed immediate reap retries while the live Unix guardian stays alive", %{
      tmp_dir: root
    } do
      use_state_dir(root)
      {listener, number} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener) end)

      victim = start_tree(number)
      children = connections(listener, ["child", "grandchild"])
      {_, child_sock} = children["child"]
      {_, grandchild_sock} = children["grandchild"]

      guardian = Process.whereis(Guardian)

      {:running, %{port: worker_port, lease: lease, id: victim_id}} =
        :sys.get_state(victim, 2_000)

      {:os_pid, helper_pid} = Port.info(worker_port, :os_pid)

      pending_ref = make_ref()

      :ok =
        :telemetry.attach(
          pending_ref,
          [:ab, :process, :cleanup_pending],
          &__MODULE__.receipt_event/4,
          {self(), pending_ref}
        )

      on_exit(fn -> :telemetry.detach(pending_ref) end)
      guardian_ref = watch_guardians()

      helper = :ab_process |> :code.priv_dir() |> List.to_string() |> Path.join("process.sh")
      locker_script = Path.join(root, "hold_reap_lock.sh")

      File.write!(locker_script, """
      #!/usr/bin/env bash
      source "$1"
      acquire_reap_lock "$2" 5 || exit 2
      printf 'LOCKED\\n'
      IFS= read -r _ || :
      release_reap_lock
      """)

      File.chmod!(locker_script, 0o700)
      {:ok, bash} = TestFixture.unix_helper_shell()
      args = ["--noprofile", "--norc", locker_script, helper, lease]
      {:ok, locker_launch} = Executable.prepare(bash, args, "")
      locker = TestFixture.port(locker_launch, line: 1024)

      try do
        assert_receive {^locker, {:data, {:eol, "LOCKED"}}}, 10_000
        TestFixture.die(helper_pid)
        assert {:error, _reason} = Runner.next(victim, 16_000)
        assert_receive {^pending_ref, ^victim_id}, 5_000
        assert Process.whereis(Guardian) == guardian
        assert File.exists?(lease)

        assert Port.command(locker, "unlock\n")
        assert_receive {^locker, {:exit_status, 0}}, 10_000

        assert_receive {^guardian_ref, :reap_recovered, ^guardian}, 15_000
        assert Process.whereis(Guardian) == guardian
        refute File.exists?(lease)
        TestFixture.dead(child_sock)
        TestFixture.dead(grandchild_sock)
      after
        if Port.info(locker), do: Port.close(locker)
      end
    end

    @tag :tmp_dir
    test "many stale vanished leases in a dead session do not stall guardian boot", %{
      tmp_dir: root
    } do
      dead_session = Path.join(root, "s-" <> Transport.id())
      File.mkdir_p!(dead_session)
      File.write!(Path.join(dead_session, "owner"), "9999999\nwrong-boot:1\n/bin/bash\n")

      for i <- 1..120 do
        id = Transport.id()
        lease = Transport.lease_path(dead_session, id)
        File.mkdir_p!(Path.dirname(lease))

        File.write!(
          lease,
          "9999999\nwrong-boot:1\n/process.sh group #{id}\n"
        )

        # Mix truncated receipts with absent receipts to cover pure-Bash receipt validation.
        if rem(i, 2) == 0 do
          File.write!(lease <> ".done", "cle")
        end
      end

      started = System.monotonic_time(:millisecond)
      use_state_dir(root)
      assert {:ok, _session} = Guardian.session()
      elapsed_ms = System.monotonic_time(:millisecond) - started
      assert elapsed_ms < 5_000
      assert File.exists?(dead_session)
    end

    @tag :tmp_dir
    test "hard-killing the Unix group leader reaps the tree in live and boot recovery", %{
      tmp_dir: root
    } do
      use_state_dir(root)
      {listener, number} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener) end)
      job = start_tree(number)
      children = connections(listener, ["child", "grandchild"])
      {_, child_socket} = children["child"]
      {_, grandchild_socket} = children["grandchild"]

      {:running, %{lease: lease}} = :sys.get_state(job, 2_000)
      assert File.exists?(lease <> ".child")
      [group_pid_str | _] = lease |> File.read!() |> String.split("\n", trim: true)
      group_pid = String.to_integer(group_pid_str)

      TestFixture.die(group_pid)
      assert {:error, _reason} = Runner.next(job, 16_000)
      refute File.exists?(lease)
      refute File.exists?(lease <> ".child")
      TestFixture.dead(child_socket)
      TestFixture.dead(grandchild_socket)

      {listener2, number2} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener2) end)
      job2 = start_tree(number2)
      children2 = connections(listener2, ["child", "grandchild"])
      {_, child_socket2} = children2["child"]
      {_, grandchild_socket2} = children2["grandchild"]

      old = Process.whereis(Guardian)
      state = :sys.get_state(old, 2_000)
      {:os_pid, guardian_pid} = Port.info(state.port, :os_pid)
      {:running, %{port: worker_port2, lease: lease2}} = :sys.get_state(job2, 2_000)
      {:os_pid, helper_pid2} = Port.info(worker_port2, :os_pid)
      assert File.exists?(lease2 <> ".child")
      [group_pid2_str | _] = lease2 |> File.read!() |> String.split("\n", trim: true)
      group_pid2 = String.to_integer(group_pid2_str)

      ready = watch_guardians()
      assert :ok = :sys.suspend(old, 2_000)

      try do
        TestFixture.die(helper_pid2)
        TestFixture.die(group_pid2)
        TestFixture.die(guardian_pid)
      after
        :sys.resume(old, 2_000)
      end

      replacement = wait_guardian(ready, old)
      assert {:ok, %{dir: replacement_dir}} = Guardian.session(replacement)
      refute replacement_dir == state.dir
      refute File.exists?(state.dir)
      refute File.exists?(lease2)
      refute File.exists?(lease2 <> ".child")
      TestFixture.dead(child_socket2)
      TestFixture.dead(grandchild_socket2)
    end
  end

  @tag :tmp_dir
  test "helper loss triggers immediate guardian reap and boot recovery reaps after dual loss", %{
    tmp_dir: root
  } do
    use_state_dir(root)
    {listener, number} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)
    job = start_tree(number)
    children = connections(listener, ["child", "grandchild"])
    {_, child_socket} = children["child"]
    {_, grandchild_socket} = children["grandchild"]

    {:running, %{port: worker_port, lease: lease}} = :sys.get_state(job, 2_000)
    {:os_pid, helper_pid} = Port.info(worker_port, :os_pid)

    # Killing the worker helper directly must reap the child and grandchild via
    # the live guardian before Runner.next/2 completes.
    TestFixture.die(helper_pid)
    assert {:error, _reason} = Runner.next(job, 16_000)
    refute File.exists?(lease)
    TestFixture.dead(child_socket)
    TestFixture.dead(grandchild_socket)

    # Boot recovery also reaps a stale lease's child and grandchild when both
    # helper and guardian are killed.
    {listener2, number2} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener2) end)
    job2 = start_tree(number2)
    children2 = connections(listener2, ["child", "grandchild"])
    {_, child_socket2} = children2["child"]
    {_, grandchild_socket2} = children2["grandchild"]

    old = Process.whereis(Guardian)
    state = :sys.get_state(old, 2_000)
    {:os_pid, guardian_pid} = Port.info(state.port, :os_pid)
    {:running, %{port: worker_port2}} = :sys.get_state(job2, 2_000)
    {:os_pid, helper_pid2} = Port.info(worker_port2, :os_pid)

    ready = watch_guardians()
    # Suspend the BEAM guardian while killing both native processes so neither
    # the live guardian nor rest_for_one's worker teardown reaps child2 before
    # the replacement guardian runs boot recovery.
    assert :ok = :sys.suspend(old, 2_000)

    try do
      TestFixture.die(helper_pid2)
      TestFixture.die(guardian_pid)
    after
      :sys.resume(old, 2_000)
    end

    replacement = wait_guardian(ready, old)
    assert {:ok, %{dir: replacement_dir}} = Guardian.session(replacement)
    refute replacement_dir == state.dir
    refute File.exists?(state.dir)
    TestFixture.dead(child_socket2)
    TestFixture.dead(grandchild_socket2)
  end

  if AB.Platform.os_family() == :windows do
    @tag :tmp_dir
    test "a locked lease keeps the Windows guardian and healthy jobs up, then retries", %{
      tmp_dir: root
    } do
      use_state_dir(root)
      {listener, number} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener) end)

      healthy_launch = TestFixture.elixir(TestFixture.heartbeat(number, "healthy"))
      assert {:ok, healthy} = Runner.start(healthy_launch, timeout: 50_000)

      {"healthy", _, healthy_sock} = TestFixture.accept(listener, ["healthy"])

      victim = start_tree(number)
      children = connections(listener, ["child", "grandchild"])
      {_, child_sock} = children["child"]
      {_, grandchild_sock} = children["grandchild"]

      guardian = Process.whereis(Guardian)

      {:running, %{port: worker_port, lease: lease, id: victim_id}} =
        :sys.get_state(victim, 2_000)

      {:os_pid, helper_pid} = Port.info(worker_port, :os_pid)

      pending_ref = make_ref()

      :ok =
        :telemetry.attach(
          pending_ref,
          [:ab, :process, :cleanup_pending],
          &__MODULE__.receipt_event/4,
          {self(), pending_ref}
        )

      on_exit(fn -> :telemetry.detach(pending_ref) end)
      guardian_ref = watch_guardians()

      locker_script = Path.join(root, "lock_lease.ps1")

      File.write!(locker_script, """
      param([string]$Path)
      $ErrorActionPreference = 'Stop'
      $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
      try {
          [Console]::Write("LOCKED`n")
          [Console]::Out.Flush()
          [void][Console]::In.ReadLine()
      } finally {
          $stream.Dispose()
      }
      [Environment]::Exit(0)
      """)

      exe =
        Path.join(
          System.get_env("SystemRoot"),
          "System32/WindowsPowerShell/v1.0/powershell.exe"
        )

      {:ok, executable} = Executable.resolve(exe)

      args = [
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        locker_script,
        lease
      ]

      {:ok, locker_launch} = Executable.prepare(executable, args, "")
      locker = TestFixture.port(locker_launch, line: 1024)

      try do
        assert_receive {^locker, {:data, {:eol, "LOCKED"}}}, 10_000
        TestFixture.die(helper_pid)
        assert {:error, _reason} = Runner.next(victim, 16_000)
        assert_receive {^pending_ref, ^victim_id}, 5_000

        # The locked lease must not take down the guardian or unrelated healthy jobs.
        assert Process.whereis(Guardian) == guardian
        assert :ok = :gen_tcp.send(healthy_sock, "probe\n")
        assert {:ok, "alive\n"} = :gen_tcp.recv(healthy_sock, 0, 5_000)

        assert Port.command(locker, "unlock\n")
        assert_receive {^locker, {:exit_status, 0}}, 10_000

        assert_receive {^guardian_ref, :reap_recovered, ^guardian}, 15_000
        assert Process.whereis(Guardian) == guardian
        refute File.exists?(lease)
        TestFixture.dead(child_sock)
        TestFixture.dead(grandchild_sock)

        assert :ok = :gen_tcp.send(healthy_sock, "exit\n")
        assert Runner.next(healthy, 12_000) == {:ok, {:exit, 0}}
      after
        if Port.info(locker), do: Port.close(locker)
      end
    end

    @tag :tmp_dir
    test "Windows keeps sidecar cleanup pending while .child is held without delete sharing", %{
      tmp_dir: root
    } do
      use_state_dir(root)
      {listener, number} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener) end)

      launch = TestFixture.elixir(TestFixture.heartbeat(number, "victim"))
      assert {:ok, victim} = Runner.start(launch, timeout: 50_000)
      {"victim", _, victim_sock} = TestFixture.accept(listener, ["victim"])

      guardian = Process.whereis(Guardian)
      {:running, %{lease: lease, id: victim_id}} = :sys.get_state(victim, 2_000)
      child_sidecar = lease <> ".child"
      assert File.exists?(child_sidecar)

      pending_ref = make_ref()

      :ok =
        :telemetry.attach(
          pending_ref,
          [:ab, :process, :cleanup_pending],
          &__MODULE__.receipt_event/4,
          {self(), pending_ref}
        )

      on_exit(fn -> :telemetry.detach(pending_ref) end)
      guardian_ref = watch_guardians()

      locker_script = Path.join(root, "lock_child_sidecar.ps1")

      File.write!(locker_script, """
      param([string]$Path)
      $ErrorActionPreference = 'Stop'
      $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
      try {
          [Console]::Write("LOCKED`n")
          [Console]::Out.Flush()
          [void][Console]::In.ReadLine()
      } finally {
          $stream.Dispose()
      }
      [Environment]::Exit(0)
      """)

      exe =
        Path.join(
          System.get_env("SystemRoot"),
          "System32/WindowsPowerShell/v1.0/powershell.exe"
        )

      {:ok, executable} = Executable.resolve(exe)

      args = [
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        locker_script,
        child_sidecar
      ]

      {:ok, locker_launch} = Executable.prepare(executable, args, "")
      locker = TestFixture.port(locker_launch, line: 1024)

      try do
        assert_receive {^locker, {:data, {:eol, "LOCKED"}}}, 10_000
        assert :ok = :gen_tcp.send(victim_sock, "exit\n")
        assert Runner.next(victim, 16_000) == {:ok, {:exit, 0}}
        assert_receive {^pending_ref, ^victim_id}, 5_000
        assert Process.whereis(Guardian) == guardian
        assert File.exists?(child_sidecar)
        assert File.exists?(lease <> ".done")
        refute_receive {^guardian_ref, :reap_recovered, ^guardian}, 1_500

        assert Port.command(locker, "unlock\n")
        assert_receive {^locker, {:exit_status, 0}}, 10_000

        assert_receive {^guardian_ref, :reap_recovered, ^guardian}, 15_000
        refute File.exists?(lease)
        refute File.exists?(child_sidecar)
        refute File.exists?(lease <> ".done")
      after
        if Port.info(locker), do: Port.close(locker)
      end
    end

    @tag :tmp_dir
    test "Windows boot recovery clears half-finished cleanup leftovers after target death", %{
      tmp_dir: root
    } do
      use_state_dir(root)
      {listener, number} = TestFixture.listen()
      on_exit(fn -> :gen_tcp.close(listener) end)

      job = start_tree(number)
      children = connections(listener, ["child", "grandchild"])
      {child_pid, child_sock} = children["child"]
      {_, grandchild_sock} = children["grandchild"]

      old = Process.whereis(Guardian)
      state = :sys.get_state(old, 2_000)
      {:os_pid, guardian_pid} = Port.info(state.port, :os_pid)
      {:running, %{port: worker_port, lease: lease}} = :sys.get_state(job, 2_000)
      {:os_pid, helper_pid} = Port.info(worker_port, :os_pid)
      assert File.exists?(lease)
      assert File.exists?(lease <> ".child")

      ready = watch_guardians()
      assert :ok = :sys.suspend(old, 2_000)

      try do
        TestFixture.die(child_pid)
        TestFixture.die(helper_pid)
        TestFixture.die(guardian_pid)
      after
        :sys.resume(old, 2_000)
      end

      replacement = wait_guardian(ready, old)
      assert {:ok, %{dir: replacement_dir}} = Guardian.session(replacement)
      refute replacement_dir == state.dir
      refute File.exists?(lease)
      refute File.exists?(lease <> ".child")
      refute File.exists?(state.dir)
      TestFixture.dead(child_sock)
      TestFixture.dead(grandchild_sock)
    end

    @tag :tmp_dir
    test "Windows Stop-RemainingChildren retries transient CIM failures and returns false when they persist",
         %{
           tmp_dir: root
         } do
      helper = Application.app_dir(:ab_process, "priv/process.ps1")
      script = Path.join(root, "cim_timeout.ps1")

      File.write!(script, """
      . '#{String.replace(helper, "'", "''")}'
      $script:calls = 0
      function Get-CimInstance {
          $script:calls++
          if ($script:calls -eq 1) { throw [TimeoutException]::new('first timeout') }
          return @()
      }
      $p = [Diagnostics.Process]::GetCurrentProcess()
      $recovered = Stop-RemainingChildren $p
      if (-not $recovered -or $script:calls -ne 2) { exit 2 }

      $script:calls = 0
      function Get-CimInstance {
          $script:calls++
          throw [TimeoutException]::new('persistent timeout')
      }
      $ok = Stop-RemainingChildren $p
      if ($ok -or $script:calls -ne 2) { exit 3 }
      exit 0
      """)

      exe =
        Path.join(
          System.get_env("SystemRoot"),
          "System32/WindowsPowerShell/v1.0/powershell.exe"
        )

      {:ok, executable} = Executable.resolve(exe)

      {:ok, launch} =
        Executable.prepare(
          executable,
          ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script],
          ""
        )

      port = TestFixture.port(launch)

      assert_receive {^port, {:exit_status, 0}}, 10_000
    end
  end

  @tag :tmp_dir
  test "an early parent exit completes even when it has a live grandchild", %{tmp_dir: root} do
    {listener, number} = TestFixture.listen()

    if AB.Platform.os_family() == :windows do
      job = start_tree(number)
      children = connections(listener, ["child", "grandchild"])
      {_, parent} = children["child"]
      {_, grandchild} = children["grandchild"]
      assert :ok = :gen_tcp.send(parent, "exit\n")
      assert Runner.next(job, 16_000) == {:ok, {:exit, 0}}
      TestFixture.dead(parent)

      if windows_cim?(root) do
        TestFixture.dead(grandchild)
      end
    else
      assert {:ok, job} = Runner.start(unix_early_exit_launch(number, root), timeout: 50_000)
      children = connections(listener, ["child", "grandchild", "great_grandchild"])
      {_, parent} = children["child"]
      {_, grandchild} = children["grandchild"]
      {_, great_grandchild} = children["great_grandchild"]
      assert :ok = :gen_tcp.send(parent, "exit\n")
      assert Runner.next(job, 16_000) == {:ok, {:exit, 0}}
      TestFixture.dead(parent)
      TestFixture.dead(grandchild)
      TestFixture.dead(great_grandchild)
    end
  end

  @tag :tmp_dir
  test "a detached descendant remains independently controllable", %{tmp_dir: root} do
    {listener, number} = TestFixture.listen()
    launch = detached_launch(number, root)
    assert {:ok, job} = Runner.start(launch)
    detached = detached_connection(listener)
    assert :ok = Runner.cancel(job)
    assert Runner.next(job, 16_000) == {:error, :cancelled}

    if match?({:win32, _}, :os.type()) do
      # On Windows, KILL_ON_JOB_CLOSE Win32 Job Objects (#150) reap even detached
      # descendants on cancel/timeout, closing the heartbeat socket cleanly.
      assert {:error, :closed} = :gen_tcp.recv(detached, 0, 5_000)
    else
      assert :ok = :gen_tcp.send(detached, "probe\n")
      assert {:ok, "alive\n"} = :gen_tcp.recv(detached, 0, 5_000)
    end

    :gen_tcp.close(detached)
  end

  test "admission rejects excess children and abrupt worker deaths free slots" do
    launch = TestFixture.elixir(~S|IO.binread(:stdio, :eof)|)

    jobs =
      for _ <- 1..32 do
        assert {:ok, job} = Runner.start(launch, stdin: :open, timeout: 60_000)
        job
      end

    assert Runner.start(launch) == {:error, :overloaded}

    for job <- Enum.shuffle(jobs) do
      ref = Process.monitor(job)
      Process.exit(job, :kill)
      assert_receive {:DOWN, ^ref, :process, ^job, _}, 3_000
    end

    wait_until(
      fn ->
        guardian = :sys.get_state(Guardian, 2_000)

        DynamicSupervisor.count_children(AB.Process.Children).active == 0 and
          map_size(:sys.get_state(Admissions, 2_000).in_flight) == 0 and
          map_size(guardian.workers) == 0 and
          map_size(guardian.in_flight_reaps) == 0 and
          guardian.pending_reaps == [] and
          guardian.phase == :ready
      end,
      30_000
    )

    assert {:ok, job} = Runner.start(TestFixture.elixir("IO.puts(43)"), timeout: 45_000)
    assert Runner.next(job, 30_000) == {:ok, {:line, "43"}}
    assert Runner.next(job, 30_000) == {:ok, {:exit, 0}}
  end

  @tag :tmp_dir
  test "killing a Registry partition during a running job survives the next orphan sweep", %{
    tmp_dir: root
  } do
    use_state_dir(root)
    {listener, number} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    launch = TestFixture.elixir(TestFixture.heartbeat(number, "survivor"))
    assert {:ok, job} = Runner.start(launch, timeout: 50_000)
    {"survivor", _, sock} = TestFixture.accept(listener, ["survivor"])
    on_exit(fn -> :gen_tcp.close(sock) end)

    {:running, %{id: id, lease: lease}} = :sys.get_state(job, 2_000)
    assert [{^job, _}] = Registry.lookup(AB.Process.Registry, id)

    guardian = Process.whereis(Guardian)
    guardian_ref = watch_guardians()
    assert {:ok, %{dir: session_dir}} = Guardian.session(guardian)

    partitions =
      for {_cid, pid, :worker, _mods} <- Supervisor.which_children(AB.Process.Registry),
          is_pid(pid),
          do: pid

    assert partitions != []

    refs =
      for pid <- partitions do
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        {ref, pid}
      end

    for {ref, pid} <- refs do
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000
    end

    wait_until(
      fn ->
        try do
          Registry.lookup(AB.Process.Registry, id) == []
        rescue
          ArgumentError -> false
        end
      end,
      2_000
    )

    assert Registry.lookup(AB.Process.Registry, id) == []

    orphan_id = Transport.id()
    orphan_lease = Transport.lease_path(session_dir, orphan_id)
    File.mkdir_p!(Path.dirname(orphan_lease))
    File.write!(orphan_lease, "9999999\nold\nhelper\n")
    File.write!(orphan_lease <> ".done", "clean\n")

    send(guardian, :orphan_sweep)
    assert_receive {^guardian_ref, :reap_recovered, ^guardian}, 10_000
    refute File.exists?(orphan_lease)

    assert Process.alive?(job)
    assert File.exists?(lease)
    assert :ok = :gen_tcp.send(sock, "probe\n")
    assert {:ok, "alive\n"} = :gen_tcp.recv(sock, 0, 5_000)
    assert :ok = :gen_tcp.send(sock, "exit\n")
    assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
  end

  @tag :tmp_dir
  test "job admission respects its deadline when the child supervisor is suspended", %{
    tmp_dir: root
  } do
    marker = Path.join(root, "never_launched")
    launch = TestFixture.elixir("File.write!(#{inspect(marker)}, \"ran\")")

    assert :ok = :sys.suspend(AB.Process.Children, 2_000)

    try do
      assert Runner.start(launch, timeout: 200) == {:error, :admission_timeout}
    after
      :sys.resume(AB.Process.Children, 2_000)
    end

    assert {:ok, job} = Runner.start(TestFixture.elixir("IO.puts(99)"))
    assert Runner.next(job, 12_000) == {:ok, {:line, "99"}}
    assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
    refute File.exists?(marker)
  end

  @tag :tmp_dir
  test "job admission does not hang when AB.Process.Tasks is suspended", %{tmp_dir: root} do
    marker = Path.join(root, "tasks_suspended_launch")
    launch = TestFixture.elixir("File.write!(#{inspect(marker)}, \"ran\")")
    assert :ok = :sys.suspend(AB.Process.Tasks, 2_000)

    try do
      started = System.monotonic_time(:millisecond)
      assert Runner.start(launch, timeout: 200) == {:error, :admission_timeout}
      assert System.monotonic_time(:millisecond) - started < 2_000
    after
      :sys.resume(AB.Process.Tasks, 2_000)
    end

    wait_until(
      fn ->
        map_size(:sys.get_state(Admissions, 2_000).in_flight) == 0
      end,
      5_000
    )

    assert {:ok, job} = Runner.start(TestFixture.elixir("IO.puts(77)"))
    assert Runner.next(job, 12_000) == {:ok, {:line, "77"}}
    assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
    refute File.exists?(marker)
  end

  test "crashing Admissions leaves running children alive" do
    launch = TestFixture.elixir(~S|IO.puts("ready"); IO.binread(:stdio, :eof)|)
    assert {:ok, job} = Runner.start(launch, stdin: :open, timeout: 30_000)
    assert Runner.next(job, 12_000) == {:ok, {:line, "ready"}}

    old_admissions = Process.whereis(Admissions)
    assert is_pid(old_admissions)
    ref = Process.monitor(old_admissions)
    Process.exit(old_admissions, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_admissions, :killed}, 2_000

    wait_until(
      fn ->
        pid = Process.whereis(Admissions)
        is_pid(pid) and pid != old_admissions
      end,
      2_000
    )

    assert Process.alive?(job)
    assert :ok = Runner.close_stdin(job)
    assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}

    assert {:ok, next_job} = Runner.start(TestFixture.elixir("IO.puts(55)"))
    assert Runner.next(next_job, 12_000) == {:ok, {:line, "55"}}
    assert Runner.next(next_job, 12_000) == {:ok, {:exit, 0}}
  end

  @tag :tmp_dir
  test "timed-out starter releases its admission slot and leaks no child", %{tmp_dir: root} do
    marker = Path.join(root, "abandoned_starter")
    launch = TestFixture.elixir("File.write!(#{inspect(marker)}, \"ran\")")
    children_pid = Process.whereis(AB.Process.Children)
    assert is_pid(children_pid)

    assert :ok = :sys.suspend(children_pid, 2_000)

    try do
      assert Runner.start(launch, timeout: 100) == {:error, :admission_timeout}

      wait_until(
        fn ->
          map_size(:sys.get_state(Admissions, 2_000).in_flight) == 0
        end,
        2_000
      )
    after
      :sys.resume(children_pid, 2_000)
    end

    wait_until(
      fn ->
        elem(Process.info(children_pid, :message_queue_len), 1) == 0
      end,
      2_000
    )

    assert DynamicSupervisor.which_children(AB.Process.Children) == []
    refute File.exists?(marker)
  end

  @tag native_process: false
  test "Admissions bounds concurrent incoming requests and sets max_heap_size" do
    admissions_pid = Process.whereis(Admissions)
    assert is_pid(admissions_pid)
    {:max_heap_size, %{size: size, kill: true}} = Process.info(admissions_pid, :max_heap_size)
    assert size > 0

    pool = start_supervised!(Task.Supervisor)
    assert :ok = :sys.suspend(admissions_pid, 2_000)

    try do
      tasks =
        for _ <- 1..96 do
          Task.Supervisor.async_nolink(pool, fn ->
            request_admission(nil, 500)
          end)
        end

      results = Enum.map(tasks, &Task.await(&1, 5_000))
      {:message_queue_len, qlen} = Process.info(admissions_pid, :message_queue_len)

      assert qlen <= 64
      assert Enum.count(results, &(&1 == {:error, :overloaded})) >= 32
      assert Enum.count(results, &(&1 == {:error, :admission_timeout})) == qlen
      assert Enum.all?(results, &(&1 in [{:error, :overloaded}, {:error, :admission_timeout}]))

      assert pending_admission_calls() == qlen
    after
      :sys.resume(admissions_pid, 2_000)
    end

    assert_admission_recovers()
  end

  @tag native_process: false
  test "timed-out admission requests keep the queue full until Admissions drains it" do
    admissions_pid = Process.whereis(Admissions)
    cap = 64
    expired_at = System.monotonic_time(:millisecond) - 1
    start = fn -> Admissions.start_admission(self(), make_ref(), nil, expired_at, 0) end
    assert :ok = :sys.suspend(admissions_pid, 2_000)

    try do
      for _ <- 1..cap do
        assert start.() == {:error, :admission_timeout}
      end

      assert Process.info(admissions_pid, :message_queue_len) == {:message_queue_len, cap}

      for _ <- 1..cap do
        assert start.() == {:error, :overloaded}
        assert Process.info(admissions_pid, :message_queue_len) == {:message_queue_len, cap}
      end

      assert pending_admission_calls() == cap
    after
      :sys.resume(admissions_pid, 2_000)
    end

    assert_admission_recovers()
  end

  @tag native_process: false
  test "Admissions recovers every queued slot after the callers are killed" do
    admissions_pid = Process.whereis(Admissions)
    pool = start_supervised!(Task.Supervisor)
    cap = 64
    assert :ok = :sys.suspend(admissions_pid, 2_000)

    try do
      callers =
        for _ <- 1..cap do
          {:ok, pid} = Task.Supervisor.start_child(pool, fn -> request_admission(nil, 60_000) end)
          {pid, Process.monitor(pid)}
        end

      wait_until(
        fn -> Process.info(admissions_pid, :message_queue_len) == {:message_queue_len, cap} end,
        5_000
      )

      for {pid, _ref} <- callers, do: Process.exit(pid, :kill)

      for {pid, ref} <- callers do
        assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000
      end

      assert pending_admission_calls() == cap
    after
      :sys.resume(admissions_pid, 2_000)
    end

    assert_admission_recovers()
  end

  test "stalled child supervisor caps in-flight admissions without queuing launch data" do
    pool = start_supervised!(Task.Supervisor)
    large_input = :binary.copy("Z", 256 * 1024)
    large_launch = TestFixture.elixir("IO.puts(1)", [], large_input)
    children_pid = Process.whereis(AB.Process.Children)
    assert is_pid(children_pid)

    assert :ok = :sys.suspend(children_pid, 2_000)

    try do
      tasks =
        for _ <- 1..32 do
          Task.Supervisor.async_nolink(pool, fn ->
            Runner.start(large_launch, timeout: 100)
          end)
        end

      for task <- tasks do
        assert Task.await(task, 5_000) == {:error, :admission_timeout}
      end

      wait_until(
        fn ->
          elem(Process.info(children_pid, :message_queue_len), 1) == 32
        end,
        2_000
      )

      assert Runner.start(large_launch, timeout: 500) == {:error, :overloaded}

      {:message_queue_len, qlen} = Process.info(children_pid, :message_queue_len)
      {:messages, messages} = Process.info(children_pid, :messages)
      assert qlen == 32
      assert :erlang.external_size(messages) < 64 * 1024
    after
      :sys.resume(children_pid, 2_000)
    end

    wait_until(
      fn ->
        map_size(:sys.get_state(Admissions, 2_000).in_flight) == 0
      end,
      5_000
    )

    assert {:ok, job} = Runner.start(TestFixture.elixir("IO.puts(88)"))
    assert Runner.next(job, 12_000) == {:ok, {:line, "88"}}
    assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
  end

  test "a stalled task supervisor does not delay existing starter deadlines in Admissions" do
    children_pid = Process.whereis(AB.Process.Children)
    tasks_pid = Process.whereis(AB.Process.Tasks)
    assert is_pid(children_pid)
    assert is_pid(tasks_pid)

    assert {:ok, session} = Guardian.session()

    :sys.suspend(children_pid)

    on_exit(fn ->
      try do
        :sys.resume(children_pid, 2_000)
      catch
        _, _ -> :ok
      end
    end)

    t1 = make_ref()
    d1 = System.monotonic_time(:millisecond) + 250
    assert {:ok, s1} = Admissions.start_admission(self(), t1, session, d1, 2_000)
    s1_ref = Process.monitor(s1)

    :sys.suspend(tasks_pid)

    on_exit(fn ->
      try do
        :sys.resume(tasks_pid, 2_000)
      catch
        _, _ -> :ok
      end
    end)

    caller2 =
      Task.async(fn ->
        t2 = make_ref()
        d2 = System.monotonic_time(:millisecond) + 600
        Admissions.start_admission(self(), t2, session, d2, 2_000)
      end)

    # S1 must still be killed promptly at its ~250ms deadline despite stalled AB.Process.Tasks.
    assert_receive {:DOWN, ^s1_ref, :process, ^s1, :killed}, 1_000
    assert Admissions.cancelled?(t1)
    assert {:error, :admission_timeout} = Task.await(caller2, 3_000)

    :sys.resume(tasks_pid, 2_000)
    :sys.resume(children_pid, 2_000)

    wait_until(
      fn ->
        map_size(:sys.get_state(Admissions, 2_000).in_flight) == 0
      end,
      5_000
    )
  end

  @tag :tmp_dir
  test "an initialized worker never launches without a timely admission ack", %{tmp_dir: root} do
    marker = Path.join(root, "unacked_launch")
    launch = TestFixture.elixir("File.write!(#{inspect(marker)}, \"ran\")")
    assert {:ok, spec} = Transport.encode(launch, 1024 * 1024)
    assert {:ok, session} = Guardian.session()

    token1 = make_ref()
    :ets.insert(Admissions, {token1, 0})
    on_exit(fn -> :ets.delete(Admissions, token1) end)
    deadline1 = System.monotonic_time(:millisecond) + 120

    assert {:ok, worker1} =
             DynamicSupervisor.start_child(
               AB.Process.Children,
               {Worker, {self(), token1, session, deadline1}}
             )

    ref1 = Process.monitor(worker1)
    assert {:awaiting_ack, _} = :sys.get_state(worker1, 2_000)
    assert_receive {:DOWN, ^ref1, :process, ^worker1, :normal}, 2_000

    token2 = make_ref()
    :ets.insert(Admissions, {token2, 0})
    on_exit(fn -> :ets.delete(Admissions, token2) end)
    deadline2 = System.monotonic_time(:millisecond) + 60

    assert {:ok, worker2} =
             DynamicSupervisor.start_child(
               AB.Process.Children,
               {Worker, {self(), token2, session, deadline2}}
             )

    ref2 = Process.monitor(worker2)
    wait_until(fn -> System.monotonic_time(:millisecond) > deadline2 end, 2_000)

    opts = %{
      timeout: 5_000,
      stdin: :close,
      format: :lines,
      max_line_bytes: 1024,
      max_output_bytes: 4096
    }

    assert {:error, :admission_timeout} =
             :gen_statem.call(worker2, {:ack_admission, token2, spec, opts}, 2_000)

    assert_receive {:DOWN, ^ref2, :process, ^worker2, :normal}, 2_000
    refute File.exists?(marker)
  end

  defp request_admission(session, timeout, token \\ make_ref()) do
    deadline = System.monotonic_time(:millisecond) + timeout
    Admissions.start_admission(self(), token, session, deadline, timeout)
  end

  defp pending_admission_calls do
    [{:pending_calls, _owner, counter}] = :ets.lookup(Admissions, :pending_calls)
    :atomics.get(counter, 1)
  end

  defp assert_admission_recovers do
    wait_until(fn -> pending_admission_calls() == 0 end, 2_000)

    # Stop at acknowledgement so this assertion does not launch a native helper.
    session = %{guardian: Process.whereis(Guardian), dir: System.tmp_dir!(), helper: nil}
    token = make_ref()
    assert {:ok, _starter} = request_admission(session, 5_000, token)
    assert_receive {^token, {:ok, job}}, 5_000
    assert :ok = Runner.cancel(job)
    assert pending_admission_calls() == 0
  end

  defp wait_until(predicate, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(predicate, deadline)
  end

  defp do_wait_until(predicate, deadline) do
    if predicate.() do
      :ok
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        flunk("timed out waiting for condition")
      else
        tick = make_ref()
        Process.send_after(self(), tick, min(20, remaining))

        receive do
          ^tick -> do_wait_until(predicate, deadline)
        end
      end
    end
  end

  defp start_tree(number) do
    assert {:ok, job} =
             Runner.start(TestFixture.elixir(TestFixture.tree(number)), timeout: 50_000)

    job
  end

  defp start_owner(pool, role, launch) do
    test = self()

    owner =
      Task.Supervisor.async_nolink(pool, fn ->
        {:ok, job} = Runner.start(launch, stdin: :open, timeout: 60_000)
        send(test, {:job, role, job})

        receive do
          :finish -> :ok
        after
          60_000 -> :ok
        end
      end)

    {role, owner}
  end

  defp owner_job({role, owner}) do
    assert_receive {:job, ^role, job}, 2_000
    {owner, job, Process.monitor(job)}
  end

  defp use_state_dir(root) do
    previous = Application.fetch_env(:ab_process, :state_dir)

    on_exit(fn ->
      Application.stop(:ab_process)

      case previous do
        {:ok, path} -> Application.put_env(:ab_process, :state_dir, path)
        :error -> Application.delete_env(:ab_process, :state_dir)
      end

      assert {:ok, _} = Application.ensure_all_started(:ab_process)
    end)

    assert :ok = Application.stop(:ab_process)
    Application.put_env(:ab_process, :state_dir, root)
    assert {:ok, _} = Application.ensure_all_started(:ab_process)
  end

  defp register_without_launch(session) do
    id = Transport.id()
    assert :ok = Guardian.track_worker(id, self(), session.guardian)
    token = Transport.id()
    path = Transport.lease_path(session.dir, id)
    {:ok, listener} = Transport.listen()
    {:ok, {_, number}} = :inet.sockname(listener)

    assert {:ok, port} =
             Transport.helper(session.helper, "worker", id, [
               {"AB_PROCESS_PORT", Integer.to_string(number)},
               {"AB_PROCESS_TOKEN", token},
               {"AB_PROCESS_LEASE", path}
             ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    assert {:ok, socket} = Transport.register(listener, self(), token, path, pid, id)
    :gen_tcp.close(listener)
    {port, socket, path}
  end

  defp change_lease(path, change) do
    record = path |> File.read!() |> String.split("\n", trim: true)
    File.write!(path, Enum.join(change.(record), "\n") <> "\n")
  end

  defp connections(listener, roles, connected \\ %{})
  defp connections(_listener, [], connected), do: connected

  defp connections(listener, roles, connected) do
    {role, pid, socket} = TestFixture.accept(listener, roles)
    assert role in roles
    connections(listener, List.delete(roles, role), Map.put(connected, role, {pid, socket}))
  end

  defp inspect_launch(launch) do
    "struct!(AB.Platform.Executable.Launch, #{inspect(Map.from_struct(launch), limit: :infinity)})"
  end

  defp unix_early_exit_launch(number, root) do
    grandchild =
      TestFixture.elixir_file(
        Path.join(root, "early-grandchild.exs"),
        TestFixture.tree(number, "grandchild", "great_grandchild")
      )

    script = Path.join(root, "early-parent.sh")

    File.write!(script, """
    port=$1
    shift
    "$@" &
    exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 2
    printf 'child %s\\n' "$$" >&3
    IFS= read -r -t 30 -u 3 _ || exit 3
    exit 0
    """)

    args = [script, number, grandchild.executable | grandchild.args]
    {:ok, bash} = Executable.resolve("bash")
    {:ok, launch} = Executable.prepare(bash, args, "")
    launch
  end

  defp detached_launch(number, root) do
    if AB.Platform.os_family() == :windows do
      child =
        TestFixture.elixir_file(
          Path.join(root, "detached.exs"),
          TestFixture.heartbeat(number, "detached")
        )

      middle =
        TestFixture.elixir_file(
          Path.join(root, "middle.exs"),
          TestFixture.child_code(child) <> TestFixture.heartbeat(number, "middle")
        )

      TestFixture.elixir_file(
        Path.join(root, "parent.exs"),
        TestFixture.child_code(middle) <> TestFixture.heartbeat(number, "parent")
      )
    else
      child = TestFixture.elixir(TestFixture.heartbeat(number, "detached"))
      script = Path.join(root, "detach & fixture.sh")

      File.write!(script, """
      port=$1
      shift
      "$BASH" --noprofile --norc -c 'set -m; "$@" </dev/null >/dev/null 2>&1 &' _ "$@"
      exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 2
      printf 'parent %s\\n' "$$" >&3
      IFS= read -r -t 30 -u 3 _ || :
      """)

      args = [script, number, child.executable | child.args]
      {:ok, bash} = Executable.resolve("bash")
      {:ok, launch} = Executable.prepare(bash, args, "")
      launch
    end
  end

  defp detached_connection(listener) do
    if AB.Platform.os_family() == :windows do
      sockets = connections(listener, ["parent", "middle", "detached"])
      {_, middle} = sockets["middle"]
      :ok = :gen_tcp.send(middle, "exit\n")
      TestFixture.dead(middle)
      elem(sockets["detached"], 1)
    else
      sockets = connections(listener, ["parent", "detached"])
      elem(sockets["detached"], 1)
    end
  end

  defp windows_cim?(dir) do
    root = System.get_env("SystemRoot")
    exe = Path.join(root, "System32/WindowsPowerShell/v1.0/powershell.exe")
    {:ok, executable} = Executable.resolve(exe)

    script = Path.join(dir, "probe.ps1")

    File.write!(
      script,
      ~S|try { $null = Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -OperationTimeoutSec 3 -ErrorAction Stop; exit 0 } catch { exit 1 }|
    )

    args = ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script]
    {:ok, launch} = Executable.prepare(executable, args, "")
    port = TestFixture.port(launch)

    receive do
      {^port, {:exit_status, status}} -> status == 0
    after
      5_000 -> flunk("CIM capability probe timed out")
    end
  end

  defp watch_guardians do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:ab, :process, :guardian],
        &__MODULE__.guardian_event/4,
        {self(), ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  defp wait_guardian(ref, old) do
    assert_receive {^ref, guardian} when guardian != old, 20_000
    guardian
  end

  def guardian_event(_, _, %{outcome: :ready, guardian: guardian}, {test, ref}),
    do: send(test, {ref, guardian})

  def guardian_event(_, _, %{outcome: :reap_recovered, guardian: guardian}, {test, ref}),
    do: send(test, {ref, :reap_recovered, guardian})

  def guardian_event(_, _, _, _), do: :ok

  def receipt_event(_, _, %{job_id: id}, {test, ref}), do: send(test, {ref, id})

  def pause_registration(_, _, %{worker: worker, job_id: id}, test) do
    send(test, {:before_intent, self(), worker, id})

    receive do
      :resume -> :ok
    after
      10_000 -> :ok
    end
  end
end
