defmodule AB.Process.FaultTest do
  use ExUnit.Case, async: false

  alias AB.Platform.Executable
  alias AB.Process, as: Runner
  alias AB.Process.{Guardian, TestFixture, Transport}

  @moduletag :native_process
  @moduletag timeout: 100_000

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
    refute File.exists?(Path.join(dir, "r-" <> id))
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
    lease = Path.join(dir, "r-" <> id)

    try do
      assert Runner.cancel(job) == :ok
      assert {:stopping, _} = :sys.get_state(job, 2_000)
    after
      send(registration, :resume)
    end

    assert Runner.next(job, 12_000) == {:error, :cancelled}
    assert_receive {^receipt, ^id}, 4_000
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

  @tag :tmp_dir
  test "an early parent exit completes even when it has a live grandchild", %{tmp_dir: root} do
    {listener, number} = TestFixture.listen()
    job = start_tree(number)
    children = connections(listener, ["child", "grandchild"])
    {_, parent} = children["child"]
    {_, grandchild} = children["grandchild"]
    assert :ok = :gen_tcp.send(parent, "exit\n")
    assert Runner.next(job, 16_000) == {:ok, {:exit, 0}}
    TestFixture.dead(parent)

    if AB.Platform.os_family() != :windows or windows_cim?(root) do
      TestFixture.dead(grandchild)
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

    assert :ok = :gen_tcp.send(detached, "probe\n")
    assert {:ok, "alive\n"} = :gen_tcp.recv(detached, 0, 5_000)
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

    assert {:ok, job} = Runner.start(TestFixture.elixir("IO.puts(43)"))
    assert Runner.next(job, 15_000) == {:ok, {:line, "43"}}
    assert Runner.next(job, 15_000) == {:ok, {:exit, 0}}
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
    token = Transport.id()
    path = Path.join(session.dir, "r-" <> id)
    {:ok, listener} = Transport.listen()
    {:ok, {_, number}} = :inet.sockname(listener)

    assert {:ok, port} =
             Transport.helper(session.helper, "worker", id, [
               {"AB_PROCESS_PORT", Integer.to_string(number)},
               {"AB_PROCESS_TOKEN", token}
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
      File.write!(script, "set -m\n\"$@\" </dev/null >/dev/null 2>&1 &\nwait \"$!\"\n")
      {:ok, bash} = Executable.resolve("bash")
      {:ok, launch} = Executable.prepare(bash, [script, child.executable | child.args], "")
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
      {"detached", _pid, socket} = TestFixture.accept(listener, ["detached"])
      socket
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
