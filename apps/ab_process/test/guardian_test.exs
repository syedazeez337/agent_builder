defmodule AB.Process.GuardianTest do
  use ExUnit.Case, async: true

  alias AB.Process.{Guardian, TestFixture, Transport}

  @tag :tmp_dir
  test "an empty setting and absent home use the platform-normalized temp directory", %{
    tmp_dir: root
  } do
    assert {:ok, path} = Transport.state_dir("", root, nil)
    assert Path.dirname(path) == Path.expand(root)
    assert String.starts_with?(Path.basename(path), "agent-builder-process-")
    assert Transport.state_dir(nil, nil, nil) == {:error, :invalid_state_dir}
  end

  @tag :tmp_dir
  test "a transient boot failure retries at a bounded rate", %{tmp_dir: root} do
    test = self()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, test)
    on_exit(fn -> :telemetry.detach(tag) end)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         open: fn :fixture, "guardian", _, _ ->
           send(test, {:attempt, self(), System.monotonic_time(:millisecond)})
           {:error, :fixture_boot_failed}
         end}
      )

    assert_receive {:attempt, ^guardian, first}, 2_000
    assert_receive {:retry, ^guardian, 100}, 2_000
    assert_receive {:attempt, ^guardian, second}, 1_000
    assert second - first >= 100
    assert_receive {:retry, ^guardian, 200}, 1_000
    assert Guardian.session(guardian) == {:error, :guardian_unavailable}
  end

  test "immutable configuration errors don't schedule retries" do
    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:error, :invalid_state_dir}, helper: {:ok, :fixture}}
      )

    assert Guardian.session(guardian) == {:error, :guardian_unavailable}
    assert %{phase: :configuration_error, timer: nil} = :sys.get_state(guardian, 2_000)
  end

  @tag :native_process
  @tag :tmp_dir
  test "a guardian retries successfully after an unwritable state root is repaired", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "root")
    File.write!(path, "not a directory")
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:ok, path}, helper: Transport.helper_config()}
      )

    assert_receive {:retry, ^guardian, _}, 12_000
    File.rm!(path)
    File.mkdir!(path)
    assert_receive {:ready, ^guardian}, 12_000
    assert {:ok, %{dir: session}} = Guardian.session(guardian)
    assert File.dir?(session)
  end

  @tag :native_process
  @tag :tmp_dir
  test "boot clears a stale session with only a receipt and a staged write", %{tmp_dir: root} do
    old = Path.join(root, "s-" <> String.duplicate("a", 32))
    File.mkdir!(old)
    File.write!(Path.join(old, "owner"), "4294967295\nold\nexpired\n")
    File.write!(Path.join(old, "r-" <> String.duplicate("b", 32) <> ".done"), "clean\n")
    File.write!(Path.join(old, ".ab-write-fixture"), "partial")

    guardian =
      start_supervised!(
        {Guardian, name: nil, root: {:ok, root}, helper: Transport.helper_config()}
      )

    assert {:ok, %{dir: dir}} = Guardian.session(guardian)
    assert dir != old
    refute File.exists?(old)
  end

  @tag :native_process
  @tag :tmp_dir
  test "a live guardian retries transiently pending current-session REAP without restart", %{
    tmp_dir: root
  } do
    id = Transport.id()
    id2 = Transport.id()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    {listener, port_num} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{port_num}, [:binary, active: false, packet: :line], 10_000)
    IO.binwrite("READY\\n")

    loop = fn loop, seen ->
      case IO.gets("") do
        line when is_binary(line) ->
          cmd = String.trim_trailing(line)
          :ok = :gen_tcp.send(s, cmd <> "\\n")

          case cmd do
            "REAP " <> reap_id ->
              count = Map.get(seen, reap_id, 0) + 1
              status = if count == 1, do: "pending", else: "ok"
              IO.binwrite("REAPED " <> reap_id <> " " <> status <> "\\n")
              loop.(loop, Map.put(seen, reap_id, count))

            "SWEEP" ->
              IO.binwrite("SWEPT\\n")
              loop.(loop, seen)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop, %{})
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         sweep_min: 50,
         sweep_max: 200,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert {:ok, conn} = :gen_tcp.accept(listener, 10_000)
    on_exit(fn -> :gen_tcp.close(conn) end)
    assert_receive {:ready, ^guardian}, 10_000

    expected = "REAP #{id}\n"
    assert Guardian.reap_lease(id, 4_000, guardian) == {:error, :pending}
    assert {:ok, ^expected} = :gen_tcp.recv(conn, 0, 5_000)
    assert {:ok, ^expected} = :gen_tcp.recv(conn, 0, 5_000)
    assert_receive {:reap_recovered, ^guardian}, 5_000
    assert Process.alive?(guardian)

    expected2 = "REAP #{id2}\n"
    assert Guardian.schedule_reap(id2, 1_000, guardian) == :ok
    assert {:ok, ^expected2} = :gen_tcp.recv(conn, 0, 5_000)
    assert {:ok, ^expected2} = :gen_tcp.recv(conn, 0, 5_000)
    assert_receive {:reap_recovered, ^guardian}, 5_000
    assert %{pending_reaps: []} = :sys.get_state(guardian, 2_000)
  end

  @tag :native_process
  @tag :tmp_dir
  test "reap retry queue is bounded and reports overflow with telemetry and error", %{
    tmp_dir: root
  } do
    id1 = Transport.id()
    id2 = Transport.id()
    id3 = Transport.id()
    id4 = Transport.id()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    IO.binwrite("READY\\n")

    loop = fn loop ->
      case IO.gets("") do
        line when is_binary(line) ->
          case String.trim_trailing(line) do
            "REAP #{id1}" ->
              IO.binwrite("REAPED #{id1} ok\\n")
              loop.(loop)

            "REAP " <> reap_id ->
              IO.binwrite("REAPED " <> reap_id <> " pending\\n")
              loop.(loop)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop)
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         max_pending_reaps: 2,
         sweep_min: 60_000,
         sweep_max: 60_000,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert_receive {:ready, ^guardian}, 10_000

    assert Guardian.schedule_reap(id1, 1_000, guardian) == :ok
    assert Guardian.schedule_reap(id2, 1_000, guardian) == :ok
    assert Guardian.schedule_reap(id1, 1_000, guardian) == :ok
    assert Guardian.schedule_reap(id3, 1_000, guardian) == {:error, :reap_queue_full}
    assert_receive {:reap_queue_overflow, ^guardian, ^id3}, 2_000

    assert Guardian.reap_lease(id4, 4_000, guardian) == {:error, :reap_queue_full}
    assert_receive {:reap_queue_overflow, ^guardian, ^id4}, 2_000

    assert Guardian.reap_lease(id1, 4_000, guardian) == :ok
    assert Guardian.schedule_reap(id3, 1_000, guardian) == :ok
    assert %{pending_reaps: [^id2, ^id3]} = :sys.get_state(guardian, 2_000)
  end

  @tag :native_process
  @tag :tmp_dir
  test "guardian surfaces Windows Job Object assignment failure without retrying", %{
    tmp_dir: root
  } do
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    launch = TestFixture.elixir(~S|IO.binwrite("UNAVAILABLE job_object\n")|)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert_receive {:job_object_unavailable, ^guardian}, 10_000
    assert Guardian.session(guardian) == {:error, :job_object_unavailable}

    assert %{phase: :configuration_error, config_error: :job_object_unavailable, timer: nil} =
             :sys.get_state(guardian, 2_000)

    refute_receive {:retry, ^guardian, _}, 200
  end

  @tag :native_process
  @tag :tmp_dir
  test "stalled REAP prunes expired waiters, caps duplicates, and times out the guardian", %{
    tmp_dir: root
  } do
    id = Transport.id()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    stall_script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    IO.binwrite("READY\\n")
    IO.binread(:stdio, :eof)
    """

    launch = TestFixture.elixir(stall_script)

    guardian_cap =
      start_supervised!(
        Supervisor.child_spec(
          {Guardian,
           name: nil,
           root: {:ok, root},
           helper: {:ok, :fixture},
           reap_timeout: 15_000,
           sweep_min: 60_000,
           sweep_max: 60_000,
           open: fn :fixture, "guardian", _, _ ->
             {:ok, TestFixture.port(launch, line: 8192)}
           end},
          id: :guardian_cap,
          restart: :temporary
        )
      )

    assert_receive {:ready, ^guardian_cap}, 10_000

    for _ <- 1..3 do
      assert Guardian.reap_lease(id, 30, guardian_cap) == {:error, :guardian_unavailable}
    end

    assert %{in_flight_reaps: %{^id => _}, reap_waiters: %{^id => waiters}} =
             :sys.get_state(guardian_cap, 2_000)

    assert length(waiters) <= 1

    pool = start_supervised!(Task.Supervisor)
    parent = self()

    tasks =
      for _ <- 1..10 do
        Task.Supervisor.async_nolink(pool, fn ->
          result = Guardian.reap_lease(id, 5_000, guardian_cap)
          send(parent, {:waiter_result, result})
          result
        end)
      end

    assert_receive {:waiter_result, {:error, :overloaded}}, 2_000
    assert_receive {:waiter_result, {:error, :overloaded}}, 2_000

    stop_supervised!(:guardian_cap)

    for task <- tasks do
      assert Task.await(task, 2_000) in [{:error, :overloaded}, {:error, :guardian_unavailable}]
    end

    guardian_stall =
      start_supervised!(
        Supervisor.child_spec(
          {Guardian,
           name: nil,
           root: {:ok, root},
           helper: {:ok, :fixture},
           reap_timeout: 250,
           sweep_min: 60_000,
           sweep_max: 60_000,
           open: fn :fixture, "guardian", _, _ ->
             {:ok, TestFixture.port(launch, line: 8192)}
           end},
          id: :guardian_stall,
          restart: :temporary
        )
      )

    assert_receive {:ready, ^guardian_stall}, 10_000
    mon = Process.monitor(guardian_stall)

    waiter =
      Task.Supervisor.async_nolink(pool, fn ->
        Guardian.reap_lease(id, 5_000, guardian_stall)
      end)

    assert_receive {:command_timeout, ^guardian_stall}, 3_000
    assert_receive {:DOWN, ^mon, :process, ^guardian_stall, :normal}, 3_000
    assert Task.await(waiter, 3_000) == {:error, :guardian_unavailable}
  end

  @tag :native_process
  @tag :tmp_dir
  test "current-session sweep recovers queue-rejected leases and skips live workers", %{
    tmp_dir: root
  } do
    id1 = Transport.id()
    id2 = Transport.id()
    id3 = Transport.id()
    live_id = Transport.id()

    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    live_reaped = Path.join(root, "live_reaped")

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    IO.binwrite("READY\\n")

    loop = fn loop, seen ->
      case IO.gets("") do
        line when is_binary(line) ->
          case String.trim_trailing(line) do
            "REAP #{live_id}" ->
              File.write!(#{inspect(live_reaped)}, "reaped")
              IO.binwrite("REAPED #{live_id} pending\\n")
              loop.(loop, seen)

            "REAP #{id3}" ->
              count = Map.get(seen, #{inspect(id3)}, 0) + 1

              if count == 1 do
                IO.binwrite("REAPED #{id3} pending\\n")
              else
                for path <- Path.wildcard(Path.join([#{inspect(root)}, "s-*", "*", "r-#{id3}"])) do
                  File.rm(path)
                end

                IO.binwrite("REAPED #{id3} ok\\n")
              end

              loop.(loop, Map.put(seen, #{inspect(id3)}, count))

            "REAP " <> reap_id ->
              IO.binwrite("REAPED " <> reap_id <> " pending\\n")
              loop.(loop, seen)

            "SWEEP" ->
              IO.binwrite("SWEPT\\n")
              loop.(loop, seen)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop, %{})
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         max_pending_reaps: 2,
         sweep_min: 100,
         sweep_max: 200,
         orphan_sweep_interval: 60_000,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert_receive {:ready, ^guardian}, 10_000
    assert {:ok, %{dir: session_dir}} = Guardian.session(guardian)
    assert :ok = Guardian.track_worker(live_id, self(), guardian)
    rejected_lease = Transport.lease_path(session_dir, id3)
    live_lease = Transport.lease_path(session_dir, live_id)
    File.mkdir_p!(Path.dirname(rejected_lease))
    File.mkdir_p!(Path.dirname(live_lease))
    File.write!(rejected_lease, "9999999\nold\nhelper\n")
    File.write!(live_lease, "9999999\nold\nhelper\n")

    assert Guardian.schedule_reap(id1, 1_000, guardian) == :ok
    assert Guardian.schedule_reap(id2, 1_000, guardian) == :ok
    assert Guardian.schedule_reap(id3, 1_000, guardian) == {:error, :reap_queue_full}
    assert_receive {:reap_queue_overflow, ^guardian, ^id3}, 2_000

    assert_receive {:reap_recovered, ^guardian}, 5_000
    refute File.exists?(rejected_lease)
    assert File.exists?(live_lease)
    refute File.exists?(live_reaped)
    assert Process.alive?(guardian)
  end

  @tag :native_process
  @tag :tmp_dir
  test "current-session sweep reaps orphaned native helpers and spares live workers", %{
    tmp_dir: root
  } do
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: Transport.helper_config(),
         sweep_min: 100,
         sweep_max: 400,
         orphan_sweep_interval: 150}
      )

    assert_receive {:ready, ^guardian}, 15_000
    assert {:ok, session} = Guardian.session(guardian)

    live_id = Transport.id()
    orphan_id = Transport.id()
    assert :ok = Guardian.track_worker(live_id, self(), guardian)

    {live_port, live_sockets, live_lease} = register_native_helper(session, live_id)
    {orphan_port, orphan_sockets, orphan_lease} = register_native_helper(session, orphan_id)

    try do
      assert_receive {:reap_recovered, ^guardian}, 10_000
      assert_receive {^orphan_port, {:exit_status, _}}, 10_000
      refute File.exists?(orphan_lease)
      assert File.exists?(live_lease)
      assert Port.info(live_port) != nil
    after
      for socket <- Tuple.to_list(orphan_sockets), do: :gen_tcp.close(socket)
      for socket <- Tuple.to_list(live_sockets), do: :gen_tcp.close(socket)

      for port <- [live_port, orphan_port] do
        if Port.info(port) do
          ref = Port.monitor(port)

          receive do
            {^port, {:exit_status, _}} -> :ok
            {:DOWN, ^ref, :port, ^port, _} -> :ok
          after
            5_000 -> if Port.info(port), do: Port.close(port)
          end

          Port.demonitor(ref, [:flush])
        end
      end

      File.rm(live_lease)
      File.rm(live_lease <> ".done")
      File.rm(orphan_lease)
      File.rm(orphan_lease <> ".done")
    end
  end

  @tag :native_process
  @tag :tmp_dir
  test "bounded current-session scan sends at most one batch per sweep and rotates cursor", %{
    tmp_dir: root
  } do
    stuck_ids =
      for i <- 1..6 do
        i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")
      end

    reap_ids =
      for i <- 7..10 do
        i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")
      end

    reap_set = MapSet.new(reap_ids)

    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    {listener, port_num} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{port_num}, [:binary, active: false, packet: :line], 10_000)
    reap_set = MapSet.new(#{inspect(reap_ids)})
    IO.binwrite("READY\\n")

    loop = fn loop ->
      case IO.gets("") do
        line when is_binary(line) ->
          case String.trim_trailing(line) do
            "REAP " <> reap_id ->
              if MapSet.member?(reap_set, reap_id) do
                for path <-
                      Path.wildcard(Path.join([#{inspect(root)}, "s-*", "*", "r-" <> reap_id])) do
                  File.rm(path)
                end

                IO.binwrite("REAPED " <> reap_id <> " ok\\n")
              else
                IO.binwrite("REAPED " <> reap_id <> " pending\\n")
              end

              :ok = :gen_tcp.send(s, "REAP " <> reap_id <> "\\n")
              loop.(loop)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop)
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         sweep_min: 60_000,
         sweep_max: 60_000,
         orphan_sweep_interval: 60_000,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert {:ok, conn} = :gen_tcp.accept(listener, 10_000)
    on_exit(fn -> :gen_tcp.close(conn) end)
    assert_receive {:ready, ^guardian}, 10_000
    assert {:ok, %{dir: session_dir}} = Guardian.session(guardian)
    File.mkdir_p!(session_dir)

    for id <- stuck_ids ++ reap_ids do
      lease = Transport.lease_path(session_dir, id)
      File.mkdir_p!(Path.dirname(lease))
      File.write!(lease, "9999999\nold\nhelper\n")
    end

    idle_state? = &(map_size(&1.in_flight_reaps) == 0 and is_nil(&1.session_scan_task))

    send(guardian, :orphan_sweep)
    batch1 = for _ <- 1..4, do: recv_reap_id(conn)
    assert batch1 == Enum.slice(stuck_ids, 0, 4)
    assert :gen_tcp.recv(conn, 0, 150) == {:error, :timeout}
    wait_for_state(guardian, idle_state?)

    send(guardian, :orphan_sweep)
    batch2 = for _ <- 1..4, do: recv_reap_id(conn)
    assert batch2 == Enum.slice(stuck_ids, 4, 2) ++ Enum.slice(reap_ids, 0, 2)
    assert :gen_tcp.recv(conn, 0, 150) == {:error, :timeout}
    wait_for_state(guardian, idle_state?)

    send(guardian, :orphan_sweep)
    batch3 = for _ <- 1..4, do: recv_reap_id(conn)
    assert batch3 == Enum.slice(reap_ids, 2, 2) ++ Enum.slice(stuck_ids, 0, 2)
    assert :gen_tcp.recv(conn, 0, 150) == {:error, :timeout}

    for id <- reap_set do
      assert_receive {:reap_recovered, ^guardian}, 2_000
      refute File.exists?(Transport.lease_path(session_dir, id))
    end

    for id <- stuck_ids do
      assert File.exists?(Transport.lease_path(session_dir, id))
    end
  end

  @tag :native_process
  @tag :tmp_dir
  test "sharded current-session scan makes progress across many leases under a low heap cap", %{
    tmp_dir: root
  } do
    hex_digits = ~w(0 1 2 3 4 5 6 7 8 9 a b c d e f)
    shards = for a <- hex_digits, b <- hex_digits, do: a <> b

    all_ids =
      for shard <- shards, n <- 1..3 do
        shard <> (n |> Integer.to_string(16) |> String.pad_leading(30, "0"))
      end

    expected_batch1 = Enum.slice(all_ids, 0, 4)
    expected_batch2 = Enum.slice(all_ids, 4, 4)

    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    {listener, port_num} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{port_num}, [:binary, active: false, packet: :line], 10_000)
    IO.binwrite("READY\\n")

    loop = fn loop ->
      case IO.gets("") do
        line when is_binary(line) ->
          case String.trim_trailing(line) do
            "REAP " <> reap_id ->
              for path <-
                    Path.wildcard(Path.join([#{inspect(root)}, "s-*", "*", "r-" <> reap_id])) do
                File.rm(path)
              end

              IO.binwrite("REAPED " <> reap_id <> " ok\\n")
              :ok = :gen_tcp.send(s, "REAP " <> reap_id <> "\\n")
              loop.(loop)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop)
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         scan_max_heap_size: 20_000,
         sweep_min: 60_000,
         sweep_max: 60_000,
         orphan_sweep_interval: 60_000,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert {:ok, conn} = :gen_tcp.accept(listener, 10_000)
    on_exit(fn -> :gen_tcp.close(conn) end)
    assert_receive {:ready, ^guardian}, 10_000
    assert {:ok, %{dir: session_dir}} = Guardian.session(guardian)

    for shard <- shards do
      File.mkdir_p!(Path.join(session_dir, shard))
    end

    for id <- all_ids do
      File.write!(Transport.lease_path(session_dir, id), "9999999\nold\nhelper\n")
    end

    idle_state? = &(map_size(&1.in_flight_reaps) == 0 and is_nil(&1.session_scan_task))

    send(guardian, :orphan_sweep)
    batch1 = for _ <- 1..4, do: recv_reap_id(conn)
    assert batch1 == expected_batch1
    wait_for_state(guardian, idle_state?)

    send(guardian, :orphan_sweep)
    batch2 = for _ <- 1..4, do: recv_reap_id(conn)
    assert batch2 == expected_batch2
    wait_for_state(guardian, idle_state?)

    for id <- expected_batch1 ++ expected_batch2 do
      assert_receive {:reap_recovered, ^guardian}, 2_000
      refute File.exists?(Transport.lease_path(session_dir, id))
    end
  end

  @tag :native_process
  @tag :tmp_dir
  test "an oversized shard that exceeds scan_max_heap_size does not starve orphans in later shards",
       %{tmp_dir: root} do
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    {listener, port_num} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{port_num}, [:binary, active: false, packet: :line], 10_000)
    IO.binwrite("READY\\n")

    loop = fn loop ->
      case IO.gets("") do
        line when is_binary(line) ->
          case String.trim_trailing(line) do
            "REAP " <> reap_id ->
              for path <-
                    Path.wildcard(Path.join([#{inspect(root)}, "s-*", "*", "r-" <> reap_id])) do
                File.rm(path)
              end

              IO.binwrite("REAPED " <> reap_id <> " ok\\n")
              :ok = :gen_tcp.send(s, "REAP " <> reap_id <> "\\n")
              loop.(loop)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end

    loop.(loop)
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        {Guardian,
         name: nil,
         root: {:ok, root},
         helper: {:ok, :fixture},
         scan_max_heap_size: 15_000,
         sweep_min: 60_000,
         sweep_max: 60_000,
         orphan_sweep_interval: 60_000,
         open: fn :fixture, "guardian", _, _ ->
           {:ok, TestFixture.port(launch, line: 8192)}
         end}
      )

    assert {:ok, conn} = :gen_tcp.accept(listener, 10_000)
    on_exit(fn -> :gen_tcp.close(conn) end)
    assert_receive {:ready, ^guardian}, 10_000
    assert {:ok, %{dir: session_dir}} = Guardian.session(guardian)

    shard00 = Path.join(session_dir, "00")
    shard01 = Path.join(session_dir, "01")
    File.mkdir_p!(shard00)
    File.mkdir_p!(shard01)

    # Populate shard 00 with enough entries to blow the 15,000-word scan heap cap.
    for i <- 1..800 do
      hex = i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(30, "0")
      File.write!(Path.join(shard00, "r-00" <> hex), "9999999\nold\nhelper\n")
    end

    orphan_01 = "01" <> String.duplicate("a", 30)
    File.write!(Transport.lease_path(session_dir, orphan_01), "9999999\nold\nhelper\n")

    idle_state? = &(map_size(&1.in_flight_reaps) == 0 and is_nil(&1.session_scan_task))

    # First sweep crashes on oversized shard 00 and advances cursor past 00.
    send(guardian, :orphan_sweep)

    state_after_crash =
      wait_for_state(guardian, fn s ->
        idle_state?.(s) and is_binary(s.session_sweep_cursor) and
          String.starts_with?(s.session_sweep_cursor, "00")
      end)

    assert state_after_crash.session_sweep_cursor == "00" <> String.duplicate("f", 30)

    # Second sweep skips shard 00's :after phase and immediately reaps shard 01.
    send(guardian, :orphan_sweep)
    assert recv_reap_id(conn) == orphan_01
    assert_receive {:reap_recovered, ^guardian}, 2_000
    refute File.exists?(Transport.lease_path(session_dir, orphan_01))
  end

  @tag :native_process
  @tag :tmp_dir
  test "a stale command timeout queued behind REAPED does not stop a healthy guardian", %{
    tmp_dir: root
  } do
    id1 = Transport.id()
    id2 = Transport.id()
    tag = make_ref()
    :ok = :telemetry.attach(tag, [:ab, :process, :guardian], &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(tag) end)

    {listener, port_num} = TestFixture.listen()
    on_exit(fn -> :gen_tcp.close(listener) end)

    script = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{port_num}, [:binary, active: false, packet: :line], 10_000)
    IO.binwrite("READY\\n")
    "REAP " <> r1 = IO.gets("") |> String.trim_trailing()
    :ok = :gen_tcp.send(s, "GOT " <> r1 <> "\\n")
    "REAP " <> r2 = IO.gets("") |> String.trim_trailing()
    :ok = :gen_tcp.send(s, "GOT " <> r2 <> "\\n")
    {:ok, "release_1\\n"} = :gen_tcp.recv(s, 0, 10_000)
    IO.binwrite("REAPED " <> r1 <> " ok\\n")
    :ok = :gen_tcp.send(s, "SENT " <> r1 <> "\\n")
    {:ok, "release_2\\n"} = :gen_tcp.recv(s, 0, 10_000)
    IO.binwrite("REAPED " <> r2 <> " ok\\n")
    :ok = :gen_tcp.send(s, "SENT " <> r2 <> "\\n")
    :gen_tcp.recv(s, 0, 10_000)
    """

    launch = TestFixture.elixir(script)

    guardian =
      start_supervised!(
        Supervisor.child_spec(
          {Guardian,
           name: nil,
           root: {:ok, root},
           helper: {:ok, :fixture},
           reap_timeout: 500,
           sweep_min: 60_000,
           sweep_max: 60_000,
           orphan_sweep_interval: 60_000,
           open: fn :fixture, "guardian", _, _ ->
             {:ok, TestFixture.port(launch, line: 8192)}
           end},
          id: :guardian_stale_timeout,
          restart: :temporary
        )
      )

    assert {:ok, conn} = :gen_tcp.accept(listener, 10_000)
    on_exit(fn -> :gen_tcp.close(conn) end)
    assert_receive {:ready, ^guardian}, 10_000

    pool = start_supervised!(Task.Supervisor)
    got1 = "GOT #{id1}\n"
    got2 = "GOT #{id2}\n"
    sent1 = "SENT #{id1}\n"
    sent2 = "SENT #{id2}\n"

    t1 =
      Task.Supervisor.async_nolink(pool, fn ->
        Guardian.reap_lease(id1, 5_000, guardian)
      end)

    assert {:ok, ^got1} = :gen_tcp.recv(conn, 0, 5_000)

    t2 =
      Task.Supervisor.async_nolink(pool, fn ->
        Guardian.reap_lease(id2, 5_000, guardian)
      end)

    assert {:ok, ^got2} = :gen_tcp.recv(conn, 0, 5_000)

    assert :ok = :sys.suspend(guardian, 2_000)

    try do
      assert :ok = :gen_tcp.send(conn, "release_1\n")
      assert {:ok, ^sent1} = :gen_tcp.recv(conn, 0, 5_000)

      messages =
        wait_for_mailbox(
          guardian,
          fn msgs ->
            Enum.any?(msgs, &match?({_, {:data, {:eol, "REAPED " <> _}}}, &1)) and
              Enum.any?(msgs, &match?({:command_timeout, _}, &1))
          end,
          3_000
        )

      data_idx = Enum.find_index(messages, &match?({_, {:data, {:eol, "REAPED " <> _}}}, &1))
      timeout_idx = Enum.find_index(messages, &match?({:command_timeout, _}, &1))
      assert data_idx < timeout_idx
    after
      :sys.resume(guardian, 2_000)
    end

    assert Task.await(t1, 3_000) == :ok
    assert :ok = :gen_tcp.send(conn, "release_2\n")
    assert {:ok, ^sent2} = :gen_tcp.recv(conn, 0, 5_000)
    assert Task.await(t2, 3_000) == :ok
    assert Process.alive?(guardian)
    refute_receive {:command_timeout, ^guardian}, 200
  end

  defp register_native_helper(session, id) do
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
    assert {:ok, sockets} = Transport.register(listener, self(), token, path, pid, id)
    :gen_tcp.close(listener)
    {port, sockets, path}
  end

  defp wait_for_mailbox(pid, predicate, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_mailbox(pid, predicate, deadline)
  end

  defp do_wait_for_mailbox(pid, predicate, deadline) do
    {:messages, messages} = Process.info(pid, :messages)

    if predicate.(messages) do
      messages
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        flunk("timed out waiting for expected mailbox state: #{inspect(messages)}")
      else
        tick = make_ref()
        Process.send_after(self(), tick, min(20, remaining))

        receive do
          ^tick -> do_wait_for_mailbox(pid, predicate, deadline)
        end
      end
    end
  end

  defp recv_reap_id(conn) do
    assert {:ok, "REAP " <> rest} = :gen_tcp.recv(conn, 0, 5_000)
    String.trim_trailing(rest)
  end

  defp wait_for_state(pid, predicate, timeout_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_state(pid, predicate, deadline)
  end

  defp do_wait_for_state(pid, predicate, deadline) do
    state = :sys.get_state(pid, 2_000)

    if predicate.(state) do
      state
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        flunk("timed out waiting for guardian state: #{inspect(state)}")
      else
        tick = make_ref()
        Process.send_after(self(), tick, min(20, remaining))

        receive do
          ^tick -> do_wait_for_state(pid, predicate, deadline)
        end
      end
    end
  end

  def report(_, _, %{guardian: guardian, outcome: :reap_queue_overflow, job_id: id}, test) do
    send(test, {:reap_queue_overflow, guardian, id})
  end

  def report(_, %{retry_ms: delay}, %{guardian: guardian, outcome: outcome}, test) do
    cond do
      delay > 0 ->
        send(test, {:retry, guardian, delay})

      outcome in [:ready, :reap_recovered, :job_object_unavailable, :command_timeout] ->
        send(test, {outcome, guardian})

      true ->
        :ok
    end
  end
end
