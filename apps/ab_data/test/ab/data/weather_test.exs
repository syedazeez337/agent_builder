defmodule AB.Data.WeatherTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AB.Data.BlobStore
  alias AB.Data.BlobStore.Disk
  alias AB.Data.BlobStore.FS.Local
  alias AB.Data.BlobStore.TmpTracker
  alias AB.Data.Contracts
  alias AB.Data.Hash
  alias AB.Data.ID
  alias AB.Data.JSON
  alias AB.Data.Schema
  alias AB.Data.Schema.Isolator
  alias AB.Data.Telemetry

  @moduletag :tmp_dir

  defmodule BlockingFormat do
    @behaviour JSV.FormatValidator

    @impl true
    def supported_formats, do: ["blocking-test"]

    @impl true
    def applies_to_type?("blocking-test", value), do: is_binary(value)

    @impl true
    def validate_cast("blocking-test", value) do
      send(__MODULE__, {:validator_started, self()})

      receive do
        :finish_validation -> {:ok, value}
      after
        10_000 -> exit(:test_deadline)
      end
    end
  end

  defmodule PreReadyFailure do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts), do: {:ok, opts}

    @impl GenServer
    def handle_call({:start_task, _args, _restart, _shutdown}, _from, {task_sup, test}) do
      # The task is registered with its supervisor but exits before running the
      # function that would notify the launcher it is ready.
      result =
        Task.Supervisor.start_child(task_sup, fn ->
          send(test, {:before_worker_ready, self()})

          receive do
            :exit_normally -> :ok
          after
            4_000 -> exit(:test_deadline)
          end
        end)

      {:reply, result, {task_sup, test}}
    end
  end

  defmodule FaultFS do
    @behaviour AB.Data.BlobStore.FS

    @key {__MODULE__, :agent}

    def attach(agent), do: :persistent_term.put(@key, agent)
    def detach, do: :persistent_term.erase(@key)

    defp pop_fault(op) do
      agent = :persistent_term.get(@key)

      Agent.get_and_update(agent, fn state ->
        case Map.get(state, op, []) do
          [next | rest] -> {next, Map.put(state, op, rest)}
          [] -> {:pass, state}
        end
      end)
    end

    @impl true
    def open(path, modes) do
      case pop_fault(:open) do
        :pass -> Local.open(path, modes)
        fault -> fault
      end
    end

    @impl true
    def read_chunk(io, size) do
      case pop_fault(:read_chunk) do
        :pass -> Local.read_chunk(io, size)
        {:override, fun} -> fun.(io, size)
        fault -> fault
      end
    end

    @impl true
    def write(io, data) do
      case pop_fault(:write) do
        :pass -> Local.write(io, data)
        {:side_effect, fun} -> fun.(io, data)
        fault -> fault
      end
    end

    @impl true
    def sync(io) do
      case pop_fault(:sync) do
        :pass -> Local.sync(io)
        fault -> fault
      end
    end

    @impl true
    def close(io) do
      case pop_fault(:close) do
        :pass ->
          Local.close(io)

        fault ->
          _ = Local.close(io)
          fault
      end
    end

    @impl true
    def chmod(path, mode) do
      case pop_fault(:chmod) do
        :pass -> Local.chmod(path, mode)
        fault -> fault
      end
    end

    @impl true
    def link(existing, new) do
      case pop_fault(:link) do
        :pass -> Local.link(existing, new)
        {:side_effect, fun} -> fun.(existing, new)
        fault -> fault
      end
    end

    @impl true
    def rm(path) do
      case pop_fault(:rm) do
        :pass -> Local.rm(path)
        fault -> fault
      end
    end

    @impl true
    def mkdir_p(path) do
      case pop_fault(:mkdir_p) do
        :pass -> Local.mkdir_p(path)
        fault -> fault
      end
    end

    @impl true
    def lstat(path) do
      case pop_fault(:lstat) do
        :pass -> Local.lstat(path)
        {:override, fun} -> fun.(path)
        fault -> fault
      end
    end

    @impl true
    def stat(path), do: Local.stat(path)

    @impl true
    def ls(path) do
      case pop_fault(:ls) do
        :pass -> Local.ls(path)
        {:override, fun} -> fun.(path)
        fault -> fault
      end
    end
  end

  setup do
    faults = start_supervised!({Agent, fn -> %{} end}, id: :fault_fs_agent)
    sleeps = start_supervised!({Agent, fn -> [] end}, id: :sleep_clock_agent)
    FaultFS.attach(faults)
    on_exit(fn -> FaultFS.detach() end)

    sleep_fn = fn ms ->
      Agent.update(sleeps, fn list -> list ++ [ms] end)
      :ok
    end

    %{faults: faults, sleeps: sleeps, sleep_fn: sleep_fn, win_os: fn -> :windows end}
  end

  defp set_faults(agent, map) do
    Agent.update(agent, fn _ -> map end)
  end

  defp recorded_sleeps(agent) do
    Agent.get(agent, & &1)
  end

  describe "W5 disk full, close/sync errors, and unwritable filesystem" do
    test "fails cleanly on :enospc during write and cleans up staging files", %{
      tmp_dir: root,
      faults: faults,
      sleeps: sleeps,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w5"),
          fs: FaultFS,
          sleep_fn: sleep_fn,
          os_family: win_os,
          max_retries: 3
        )

      {:ok, %{digest: existing}} = BlobStore.put(store, "already stored")
      set_faults(faults, %{write: [{:error, :enospc}]})

      log =
        capture_log(fn ->
          assert {:error, :enospc} = BlobStore.put(store, "new payload")
        end)

      assert log =~ "blob store write failed"
      assert recorded_sleeps(sleeps) == []
      assert File.ls!(store.tmp_dir) == []

      {:ok, target_path} = Disk.path_for(store, Hash.sha256("new payload"))
      shard_dir = Path.dirname(target_path)

      if File.dir?(shard_dir) do
        refute Enum.any?(File.ls!(shard_dir), &String.starts_with?(&1, ".ab-write-"))
      end

      assert {:ok, "already stored"} = BlobStore.get(store, existing)
    end

    test "fails cleanly on stream :enospc, sync :enotsup, close :eio, and :erofs mkdir_p", %{
      tmp_dir: root,
      faults: faults,
      sleeps: sleeps,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w5s"), fs: FaultFS, sleep_fn: sleep_fn, os_family: win_os)

      set_faults(faults, %{write: [:pass, {:error, :enospc}]})

      capture_log(fn ->
        assert {:error, :enospc} = BlobStore.put_stream(store, ["chunk-1", "chunk-2"])
      end)

      assert File.ls!(store.tmp_dir) == []

      # Sync failure (including :enotsup) must not be ignored.
      set_faults(faults, %{sync: [{:error, :enotsup}]})
      assert {:error, :enotsup} = BlobStore.put_stream(store, ["sync-enotsup"])
      assert File.ls!(store.tmp_dir) == []

      # Close failure before publication must abort publication and remove temp file.
      set_faults(faults, %{close: [{:error, :eio}]})

      capture_log(fn ->
        assert {:error, :eio} = BlobStore.put_stream(store, ["close-fails"])
      end)

      assert File.ls!(store.tmp_dir) == []

      set_faults(faults, %{mkdir_p: [{:error, :erofs}]})

      capture_log(fn ->
        assert {:error, :erofs} = BlobStore.put(store, "readonly fs")
      end)

      assert File.ls!(store.tmp_dir) == []
      assert recorded_sleeps(sleeps) == []
      assert {:ok, []} = BlobStore.list(store)
    end
  end

  describe "W6 Windows file locks, barrier publication, active-writer pruning, and bounded reads" do
    test "retries transient :eacces and :ebusy on stage open, link, read, and delete", %{
      tmp_dir: root,
      faults: faults,
      sleeps: sleeps,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w6"),
          fs: FaultFS,
          sleep_fn: sleep_fn,
          os_family: win_os,
          max_retries: 3,
          retry_base_ms: 10,
          retry_max_ms: 200
        )

      set_faults(faults, %{
        open: [{:error, :eacces}],
        link: [{:error, :eacces}, {:error, :ebusy}]
      })

      assert {:ok, %{digest: digest, status: :created}} = BlobStore.put(store, "locked once")
      assert recorded_sleeps(sleeps) == [10, 10, 20]

      Agent.update(sleeps, fn _ -> [] end)
      set_faults(faults, %{read_chunk: [{:error, :ebusy}]})
      assert {:ok, "locked once"} = BlobStore.get(store, digest)
      assert recorded_sleeps(sleeps) == [10]

      Agent.update(sleeps, fn _ -> [] end)
      set_faults(faults, %{rm: [{:error, :eacces}]})
      assert :ok = BlobStore.delete(store, digest)
      assert recorded_sleeps(sleeps) == [10]
    end

    test "stops after bounded lock retries and cleans up staging files", %{
      tmp_dir: root,
      faults: faults,
      sleeps: sleeps,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w6_exhaust"),
          fs: FaultFS,
          sleep_fn: sleep_fn,
          os_family: win_os,
          max_retries: 3,
          retry_base_ms: 50,
          retry_max_ms: 75
        )

      set_faults(faults, %{
        link: [{:error, :eacces}, {:error, :eacces}, {:error, :eacces}, {:error, :eacces}]
      })

      log =
        capture_log(fn ->
          assert {:error, :eacces} = BlobStore.put_stream(store, ["permanently locked"])
        end)

      assert log =~ "blob store operation failed after lock retries"
      assert recorded_sleeps(sleeps) == [50, 75, 75]
      assert File.ls!(store.tmp_dir) == []
    end

    test "barrier forces two writers past precheck with one :created and visible reads", %{
      tmp_dir: root,
      faults: faults,
      sleep_fn: sleep_fn
    } do
      writers = [
        put: &BlobStore.put/2,
        put_stream: &BlobStore.put_stream(&1, [&2])
      ]

      for {name, put_fun} <- writers do
        root = Path.join(root, "w11_barrier_#{name}")
        {:ok, store} = Disk.open(root, fs: FaultFS, sleep_fn: sleep_fn)
        assert_single_publication(store, faults, put_fun)
      end
    end

    defp assert_single_publication(store, faults, put_fun) do
      payload = "atomic-no-replace-blob-content"
      expected = Hash.sha256(payload)
      parent = self()

      rendezvous = fn existing, new ->
        ref = make_ref()
        send(parent, {:barrier_hit, self(), ref})

        receive do
          {:release, ^ref} -> Local.link(existing, new)
        after
          5_000 -> {:error, :etimedout}
        end
      end

      set_faults(faults, %{link: [{:side_effect, rendezvous}, {:side_effect, rendezvous}]})

      t1 = Task.async(fn -> put_fun.(store, payload) end)
      t2 = Task.async(fn -> put_fun.(store, payload) end)

      # Both writers passed pre-existence checks and reached hard-link commit.
      {p1, r1} =
        receive do
          {:barrier_hit, pid, ref} -> {pid, ref}
        after
          5_000 -> flunk("writer 1 never reached barrier")
        end

      {p2, r2} =
        receive do
          {:barrier_hit, pid, ref} -> {pid, ref}
        after
          5_000 -> flunk("writer 2 never reached barrier")
        end

      # Release writer 1 first, confirm reader sees the blob, then release writer 2
      # while a reader continuously checks visibility.
      send(p1, {:release, r1})

      reader =
        Task.async(fn ->
          receive do
            :start_reads -> :ok
          end

          Stream.repeatedly(fn -> BlobStore.get(store, expected) end)
          |> Enum.take(25)
        end)

      res1 =
        if p1 == t1.pid do
          Task.await(t1, 5_000)
        else
          Task.await(t2, 5_000)
        end

      assert {:ok, %{digest: ^expected, status: :created}} = res1
      send(reader.pid, :start_reads)
      send(p2, {:release, r2})

      res2 =
        if p1 == t1.pid do
          Task.await(t2, 5_000)
        else
          Task.await(t1, 5_000)
        end

      assert {:ok, %{digest: ^expected, status: :existing}} = res2

      reads = Task.await(reader, 5_000)
      assert Enum.all?(reads, &(&1 == {:ok, payload}))
    end

    test "prune_tmp/1 skips an active writer's staging file while removing orphans", %{
      tmp_dir: root,
      faults: faults,
      sleep_fn: sleep_fn
    } do
      {:ok, store} = Disk.open(Path.join(root, "w1_prune"), fs: FaultFS, sleep_fn: sleep_fn)
      orphan = Path.join(store.tmp_dir, "orphan.tmp")
      File.write!(orphan, "stale")
      parent = self()

      pause_write = fn io, data ->
        ref = make_ref()
        send(parent, {:writer_paused, self(), ref})

        receive do
          {:resume_writer, ^ref} -> Local.write(io, data)
        after
          5_000 -> {:error, :etimedout}
        end
      end

      set_faults(faults, %{write: [{:side_effect, pause_write}]})
      writer = Task.async(fn -> BlobStore.put_stream(store, ["live-payload"]) end)

      {writer_pid, ref} =
        receive do
          {:writer_paused, pid, r} -> {pid, r}
        after
          5_000 -> flunk("writer did not pause")
        end

      # Only the orphan is removed; the active writer's .tmp file survives.
      assert {:ok, 1} = Disk.prune_tmp(store)
      refute File.exists?(orphan)
      assert length(File.ls!(store.tmp_dir)) == 1

      send(writer_pid, {:resume_writer, ref})
      assert {:ok, %{status: :created}} = Task.await(writer, 5_000)
      assert File.ls!(store.tmp_dir) == []
    end

    test "prune_tmp/1 preserves a live put_stream/2 stage even if TmpTracker crashes", %{
      tmp_dir: root,
      faults: faults,
      sleep_fn: sleep_fn
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w1_tracker_crash"), fs: FaultFS, sleep_fn: sleep_fn)

      orphan = Path.join(store.tmp_dir, "orphan-after-crash.tmp")
      File.write!(orphan, "stale")
      parent = self()

      pause_write = fn io, data ->
        ref = make_ref()
        send(parent, {:writer_paused, self(), ref})

        receive do
          {:resume_writer, ^ref} -> Local.write(io, data)
        after
          5_000 -> {:error, :etimedout}
        end
      end

      set_faults(faults, %{write: [{:side_effect, pause_write}]})
      writer = Task.async(fn -> BlobStore.put_stream(store, ["survives-tracker-crash"]) end)

      {writer_pid, ref} =
        receive do
          {:writer_paused, pid, r} -> {pid, r}
        after
          5_000 -> flunk("writer did not pause")
        end

      tracker_pid = Process.whereis(TmpTracker)
      assert is_pid(tracker_pid)
      mon = Process.monitor(tracker_pid)
      Process.exit(tracker_pid, :kill)

      receive do
        {:DOWN, ^mon, :process, ^tracker_pid, :killed} -> :ok
      after
        5_000 -> flunk("TmpTracker did not exit")
      end

      wait_until(fn ->
        pid = Process.whereis(TmpTracker)
        is_pid(pid) and pid != tracker_pid
      end)

      # Only the orphan is removed; the live stage survives TmpTracker restart.
      assert {:ok, 1} = Disk.prune_tmp(store)
      refute File.exists?(orphan)
      assert length(File.ls!(store.tmp_dir)) == 1

      send(writer_pid, {:resume_writer, ref})
      assert {:ok, %{digest: digest, status: :created}} = Task.await(writer, 5_000)
      assert {:ok, "survives-tracker-crash"} = BlobStore.get(store, digest)
      assert File.ls!(store.tmp_dir) == []
    end

    test "prune_tmp/1 skips a live put/2 shard stage and removes orphaned .ab-write-* after crash",
         %{
           tmp_dir: root,
           faults: faults,
           sleep_fn: sleep_fn
         } do
      {:ok, store} = Disk.open(Path.join(root, "w1_put_shard"), fs: FaultFS, sleep_fn: sleep_fn)
      payload = "crashed-put-shard-stage"
      {:ok, target_path} = Disk.path_for(store, Hash.sha256(payload))
      shard_dir = Path.dirname(target_path)
      parent = self()
      test_sup = start_supervised!({Task.Supervisor, name: :w1_put_shard_test_sup})

      pause_write = fn io, data ->
        ref = make_ref()
        send(parent, {:put_paused, self(), ref})

        receive do
          {:resume, ^ref} -> Local.write(io, data)
        after
          5_000 -> {:error, :etimedout}
        end
      end

      set_faults(faults, %{write: [{:side_effect, pause_write}]})
      writer = Task.Supervisor.async_nolink(test_sup, fn -> BlobStore.put(store, payload) end)

      {_writer_pid, _ref} =
        receive do
          {:put_paused, pid, r} -> {pid, r}
        after
          5_000 -> flunk("put/2 writer did not pause")
        end

      # While writer is alive, prune_tmp/1 must skip the active .ab-write-* file.
      assert {:ok, 0} = Disk.prune_tmp(store)
      assert Enum.any?(File.ls!(shard_dir), &String.starts_with?(&1, ".ab-write-"))

      # Kill writer before cleanup runs; prune_tmp/1 must reclaim the shard stage.
      Task.shutdown(writer, :brutal_kill)
      assert Enum.any?(File.ls!(shard_dir), &String.starts_with?(&1, ".ab-write-"))

      assert {:ok, 1} = Disk.prune_tmp(store)
      refute Enum.any?(File.ls!(shard_dir), &String.starts_with?(&1, ".ab-write-"))
    end

    test "Disk.open/2 retries transient :eacces and list/1 fails on exhausted shard :ebusy", %{
      tmp_dir: root,
      faults: faults,
      sleeps: sleeps,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      set_faults(faults, %{mkdir_p: [{:error, :eacces}]})

      assert {:ok, store} =
               Disk.open(Path.join(root, "w6_open_and_list"),
                 fs: FaultFS,
                 sleep_fn: sleep_fn,
                 os_family: win_os,
                 max_retries: 2,
                 retry_base_ms: 10,
                 retry_max_ms: 50
               )

      assert recorded_sleeps(sleeps) == [10]

      {:ok, %{digest: d1}} = BlobStore.put(store, "blob-shard-one")
      {:ok, %{digest: d2}} = BlobStore.put(store, "blob-shard-two")
      {:ok, p1} = Disk.path_for(store, d1)
      locked_shard = Path.dirname(p1)

      # Fail every attempt to list locked_shard so retries exhaust.
      always_busy = fn path ->
        if path == locked_shard do
          {:error, :ebusy}
        else
          Local.ls(path)
        end
      end

      set_faults(faults, %{ls: List.duplicate({:override, always_busy}, 32)})

      capture_log(fn ->
        assert {:error, :ebusy} = BlobStore.list(store)
      end)

      set_faults(faults, %{})
      assert {:ok, listed} = BlobStore.list(store)
      assert listed == Enum.sort([d1, d2])
    end

    test "get/3 enforces max_bytes while reading even if lstat reports a smaller size", %{
      tmp_dir: root,
      faults: faults,
      sleep_fn: sleep_fn
    } do
      {:ok, store} =
        Disk.open(Path.join(root, "w9_read_cap"),
          fs: FaultFS,
          sleep_fn: sleep_fn,
          chunk_size: 4
        )

      {:ok, %{digest: digest}} = BlobStore.put(store, "0123456789")

      lie_stat = fn path ->
        case Local.lstat(path) do
          {:ok, %File.Stat{type: :regular} = st} -> {:ok, %{st | size: 1}}
          other -> other
        end
      end

      # First 3 lstat calls check blobs_dir, shard1, shard2; 4th checks target blob.
      set_faults(faults, %{lstat: [:pass, :pass, :pass, {:override, lie_stat}]})

      assert {:error, {:blob_too_large, seen, 3}} = BlobStore.get(store, digest, max_bytes: 3)
      assert seen > 3
    end
  end

  describe "W8/W9 bounded validation, isolated execution, and cold-start safety" do
    test "rejects oversized JSON payloads at the default limit before parsing" do
      limit = JSON.default_max_bytes()
      oversized = :binary.copy("a", limit + 1)
      expected_size = limit + 1

      assert {:error, {:payload_too_large, ^expected_size, ^limit}} = JSON.decode(oversized)

      assert {:error, {:payload_too_large, ^expected_size, ^limit}} =
               Contracts.validate_report(oversized)
    end

    test "enforces schema depth, ref count, ref chain depth, and max_errors bounds" do
      deep_schema = Enum.reduce(1..20, %{"type" => "string"}, fn _i, acc -> %{"not" => acc} end)
      assert {:error, {:schema_too_deep, 5}} = Schema.compile(deep_schema, max_schema_depth: 5)

      fanout_refs = %{
        "$defs" => %{"leaf" => %{"type" => "string"}},
        "allOf" => List.duplicate(%{"$ref" => "#/$defs/leaf"}, 12)
      }

      assert {:error, {:max_refs_exceeded, 5}} = Schema.compile(fanout_refs, max_refs: 5)

      ref_chain = %{
        "$defs" => %{
          "a" => %{"$ref" => "#/$defs/b"},
          "b" => %{"$ref" => "#/$defs/c"},
          "c" => %{"$ref" => "#/$defs/d"},
          "d" => %{"type" => "string"}
        },
        "$ref" => "#/$defs/a"
      }

      assert {:error, {:max_ref_depth_exceeded, 2}} =
               Schema.compile(ref_chain, max_ref_depth: 2)

      many_props =
        Map.new(1..20, fn i -> {"k#{i}", %{"type" => "integer"}} end)

      compiled = Schema.compile!(%{"type" => "object", "properties" => many_props})
      bad_input = Map.new(1..20, fn i -> {"k#{i}", "bad"} end)

      assert {:error, capped} = Schema.validate(compiled, bad_input, max_errors: 5)
      assert length(capped) == 5
    end

    test "enforces max_heap_words crash boundary in validate_isolated/3" do
      compiled = Schema.compile!(%{"type" => "array", "items" => %{"type" => "integer"}})
      bad_list = List.duplicate("not-an-integer", 20_000)

      assert {:error, :heap_limit_exceeded} =
               Schema.validate_isolated(compiled, bad_list, max_heap_words: 2_000, timeout: 5_000)

      assert Process.alive?(Process.whereis(AB.Data.TaskSupervisor))
    end

    test "enforces the deadline in validate_isolated/3 and kills the worker" do
      compiled =
        Schema.compile!(%{"type" => "string", "format" => "blocking-test"},
          formats: [BlockingFormat]
        )

      supervisor = start_supervised!(Task.Supervisor)
      Process.register(self(), BlockingFormat)

      caller =
        Task.Supervisor.async_nolink(supervisor, fn ->
          Schema.validate_isolated(compiled, "blocked", timeout: 2_000)
        end)

      assert_receive {:validator_started, worker}, 1_000
      monitor = Process.monitor(worker)
      assert {:ok, {:error, :timeout}} = Task.yield(caller, 5_000)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
    end

    test "isolated schema deadline covers admission when TaskSupervisor or Isolator is suspended" do
      compiled = Schema.compile!(%{"type" => "integer"})

      :sys.suspend(AB.Data.TaskSupervisor)

      t0 = System.monotonic_time(:millisecond)

      res_task_sup =
        try do
          Schema.validate_isolated(compiled, 1, timeout: 10)
        after
          :sys.resume(AB.Data.TaskSupervisor)
        end

      elapsed_task_sup = System.monotonic_time(:millisecond) - t0
      assert res_task_sup == {:error, :timeout}
      assert elapsed_task_sup < 500

      :sys.suspend(Isolator)

      t1 = System.monotonic_time(:millisecond)

      res_iso =
        try do
          Schema.validate_isolated(compiled, 1, timeout: 10)
        after
          :sys.resume(Isolator)
        end

      elapsed_iso = System.monotonic_time(:millisecond) - t1
      assert res_iso == {:error, :timeout}
      assert elapsed_iso < 500

      # Both processes stay healthy after resuming.
      assert :ok = Schema.validate_isolated(compiled, 1)
    end

    test "admission deadlines and stats stay responsive while worker startup is stalled" do
      task_sup = start_supervised!({Task.Supervisor, []}, id: :stalled_workers)
      callers = start_supervised!({Task.Supervisor, []}, id: :stalled_callers)

      iso =
        start_supervised!(
          {Isolator,
           name: :stalled_isolator, task_supervisor: task_sup, max_concurrency: 2, max_waiters: 2}
        )

      timeout = 500
      deadline_slack = 250
      parent = self()

      # Also stall the legacy launch path if it is present.
      supervisors =
        Enum.filter([Process.whereis(AB.Data.Schema.LauncherSupervisor), task_sup], &is_pid/1)

      for sup <- supervisors, do: :ok = :sys.suspend(sup, 1_000)

      try do
        tasks =
          for _ <- 1..4 do
            Task.Supervisor.async_nolink(callers, fn ->
              started = System.monotonic_time(:millisecond)

              result =
                Isolator.run(iso, :validate, timeout, 100_000, fn ->
                  send(parent, :stalled_job_ran)
                end)

              {result, System.monotonic_time(:millisecond) - started}
            end)
          end

        wait_until(fn -> match?(%{active: 2, waiters: 2}, Isolator.stats(iso)) end)

        for {result, elapsed} <- Task.await_many(tasks, timeout + deadline_slack) do
          assert result == {:error, :timeout}
          assert elapsed <= timeout + deadline_slack
        end

        wait_until(fn -> match?(%{active: 2, waiters: 0}, Isolator.stats(iso)) end)
      after
        for sup <- Enum.reverse(supervisors), do: :ok = :sys.resume(sup, 1_000)
      end

      wait_until(fn ->
        match?(%{active: 0, waiters: 0}, Isolator.stats(iso)) and
          Task.Supervisor.children(task_sup) == []
      end)

      assert :ok = Isolator.run(iso, :validate, timeout, 100_000, fn -> :ok end)
      refute_received :stalled_job_ran
    end

    test "stopping the Isolator normally kills its stalled starter" do
      task_sup = start_supervised!({Task.Supervisor, []}, id: :shutdown_workers)
      callers = start_supervised!({Task.Supervisor, []}, id: :shutdown_callers)
      parent = self()

      iso =
        start_supervised!({Isolator, name: :shutdown_isolator, task_supervisor: task_sup},
          restart: :temporary
        )

      :ok = :sys.suspend(task_sup, 1_000)

      try do
        task =
          Task.Supervisor.async_nolink(callers, fn ->
            Isolator.run(iso, :validate, 5_000, 100_000, fn ->
              send(parent, :cancelled_job_ran)
            end)
          end)

        wait_until(fn ->
          Process.info(task_sup, :message_queue_len) == {:message_queue_len, 1}
        end)

        {:links, links} = Process.info(iso, :links)
        assert [starter] = Enum.filter(links, &(:proc_lib.get_label(&1) == {Schema, :starter}))
        starter_mon = Process.monitor(starter)

        :ok = GenServer.stop(iso, :normal, 1_000)
        assert_receive {:DOWN, ^starter_mon, :process, ^starter, :killed}, 1_000
        assert {:error, {:task_crashed, :normal}} = Task.await(task, 1_000)
      after
        :ok = :sys.resume(task_sup, 1_000)
      end

      wait_until(fn -> Task.Supervisor.children(task_sup) == [] end)
      refute_received :cancelled_job_ran
    end

    test "isolated worker dies promptly when its caller dies" do
      task_sup = start_supervised!({Task.Supervisor, name: :w8_caller_death_task_sup}, id: :cd_ts)

      iso =
        start_supervised!(
          {Isolator,
           name: :w8_caller_death_iso,
           task_supervisor: task_sup,
           max_concurrency: 2,
           max_waiters: 2},
          id: :cd_iso
        )

      caller_sup = start_supervised!({Task.Supervisor, name: :w8_caller_sup}, id: :cd_cs)
      parent = self()

      caller_task =
        Task.Supervisor.async_nolink(caller_sup, fn ->
          Isolator.run(iso, :validate, 5_000, 4_000_000, fn ->
            send(parent, {:worker_running, self()})

            receive do
              :never -> :ok
            after
              5_000 -> :ok
            end
          end)
        end)

      worker_pid =
        receive do
          {:worker_running, pid} -> pid
        after
          2_000 -> flunk("isolated worker never started")
        end

      wmon = Process.monitor(worker_pid)

      :sys.suspend(iso, 1_000)

      try do
        Task.shutdown(caller_task, :brutal_kill)
        assert_receive {:DOWN, ^wmon, :process, ^worker_pid, :killed}, 1_000
      after
        :sys.resume(iso, 1_000)
      end

      wait_until(fn -> Isolator.stats(iso).active == 0 end)
    end

    test "a normal worker exit before readiness immediately replies and advances the queue" do
      task_sup = start_supervised!({Task.Supervisor, []}, id: :pre_ready_workers)
      callers = start_supervised!({Task.Supervisor, []}, id: :pre_ready_callers)
      fault = start_supervised!({PreReadyFailure, {task_sup, self()}})

      iso =
        start_supervised!(
          {Isolator,
           name: :pre_ready_isolator, task_supervisor: fault, max_concurrency: 1, max_waiters: 1}
        )

      compiled = Schema.compile!(%{"type" => "integer"})

      start_validation = fn ->
        Task.Supervisor.async_nolink(callers, fn ->
          Schema.validate_isolated(compiled, 1, isolator: iso, timeout: 4_000)
        end)
      end

      first = start_validation.()
      assert_receive {:before_worker_ready, first_worker}, 1_000
      second = start_validation.()
      wait_until(fn -> Isolator.stats(iso).waiters == 1 end)

      for {caller, worker} <- [{first, first_worker}, {second, nil}] do
        worker =
          if worker do
            worker
          else
            assert_receive {:before_worker_ready, pid}, 1_000
            pid
          end

        wait_until(fn ->
          match?({:monitored_by, [_ | _]}, Process.info(worker, :monitored_by))
        end)

        send(worker, :exit_normally)
        assert {:error, {:task_crashed, :normal}} = Task.await(caller, 1_000)
      end

      assert %{active: 0, waiters: 0} = Isolator.stats(iso)
    end

    test "the schema supervision tree recovers from child kills under concurrent validation load" do
      worker_sup = AB.Data.TaskSupervisor
      callers = start_supervised!({Task.Supervisor, []}, id: :chaos_callers)
      compiled = Schema.compile!(%{"type" => "integer"})
      handler = {__MODULE__, :chaos}
      timeout = 4_000
      parallelism = min(Isolator.stats(Isolator).max_concurrency, 4)

      :ok =
        :telemetry.attach(
          handler,
          [:ab, :data, :schema, :validate],
          &__MODULE__.pause_validation/4,
          self()
        )

      try do
        for {child, expected} <- [
              {Isolator, {:error, {:task_crashed, :isolator_down}}},
              {worker_sup, {:error, {:task_crashed, :task_supervisor_down}}}
            ] do
          tasks =
            for _index <- 1..parallelism do
              Task.Supervisor.async_nolink(callers, fn ->
                started = System.monotonic_time(:millisecond)
                result = Schema.validate_isolated(compiled, 1, timeout: timeout)
                {result, System.monotonic_time(:millisecond) - started}
              end)
            end

          for _index <- 1..parallelism do
            assert_receive :validation_paused, 1_000
          end

          assert %{active: ^parallelism} = Isolator.stats(Isolator)
          child_pid = Process.whereis(child)
          child_mon = Process.monitor(child_pid)
          Process.exit(child_pid, :kill)
          assert_receive {:DOWN, ^child_mon, :process, ^child_pid, :killed}, 1_000

          wait_until(fn ->
            match?(pid when is_pid(pid) and pid != child_pid, Process.whereis(child))
          end)

          for {result, elapsed} <- Task.await_many(tasks, 2_000) do
            assert result == expected
            assert elapsed < timeout
          end

          wait_until(fn ->
            match?(%{active: 0, waiters: 0}, Isolator.stats(Isolator)) and
              Task.Supervisor.children(worker_sup) == []
          end)
        end
      after
        :telemetry.detach(handler)
      end

      assert :ok = Schema.validate_isolated(compiled, 1, timeout: 500)
    end

    test "repeated admission timeouts cannot accumulate worker start requests" do
      task_sup = start_supervised!({Task.Supervisor, []}, id: :bounded_task_sup)

      iso =
        start_supervised!(
          {Isolator,
           name: :w8_bounded_starts, task_supervisor: task_sup, max_concurrency: 1, max_waiters: 0}
        )

      caller_sup = start_supervised!({Task.Supervisor, []}, id: :bounded_caller_sup)
      parent = self()
      run = fn -> send(parent, :expired_job_ran) end

      :sys.suspend(task_sup, 1_000)

      try do
        caller =
          Task.Supervisor.async_nolink(caller_sup, fn ->
            Isolator.run(iso, :validate, 500, 100_000, run)
          end)

        wait_until(fn ->
          Process.info(task_sup, :message_queue_len) == {:message_queue_len, 1}
        end)

        assert {:error, :timeout} = Task.await(caller, 1_000)

        for _ <- 1..10 do
          assert {:error, :overloaded} = Isolator.run(iso, :validate, 500, 100_000, run)
        end

        assert Process.info(task_sup, :message_queue_len) == {:message_queue_len, 1}
      after
        :sys.resume(task_sup, 1_000)
      end

      wait_until(fn ->
        Isolator.stats(iso).active == 0 and Task.Supervisor.children(task_sup) == []
      end)

      refute_received :expired_job_ran
      assert :ok = Isolator.run(iso, :validate, 500, 100_000, fn -> :ok end)
    end

    test "Isolator bounds concurrency and sheds excess load with :overloaded" do
      task_sup = start_supervised!({Task.Supervisor, name: :w8_pool_task_sup}, id: :pool_ts)

      iso =
        start_supervised!(
          {Isolator,
           name: :w8_pool_iso, task_supervisor: task_sup, max_concurrency: 2, max_waiters: 1},
          id: :pool_iso
        )

      parent = self()

      hold_slot = fn tag ->
        Isolator.run(iso, :validate, 5_000, 4_000_000, fn ->
          ref = make_ref()
          send(parent, {:slot_active, tag, self(), ref})

          receive do
            {:release, ^ref} -> :ok
          after
            5_000 -> {:error, :timeout}
          end
        end)
      end

      t1 = Task.async(fn -> hold_slot.(:s1) end)
      t2 = Task.async(fn -> hold_slot.(:s2) end)

      assert_receive {:slot_active, :s1, p1, r1}, 2_000
      assert_receive {:slot_active, :s2, p2, r2}, 2_000

      assert %{active: 2, waiters: 0, max_concurrency: 2, max_waiters: 1} = Isolator.stats(iso)
      assert length(Task.Supervisor.children(task_sup)) == 2

      compiled = Schema.compile!(%{"type" => "integer"})

      t3 =
        Task.async(fn ->
          Schema.validate_isolated(compiled, 7, isolator: iso, timeout: 5_000)
        end)

      wait_until(fn -> Isolator.stats(iso).waiters == 1 end)

      # Queue is full (2 active, 1 waiting); 4th caller is shed immediately.
      assert {:error, :overloaded} =
               Schema.validate_isolated(compiled, 8, isolator: iso, timeout: 5_000)

      send(p1, {:release, r1})
      send(p2, {:release, r2})

      assert :ok = Task.await(t1, 5_000)
      assert :ok = Task.await(t2, 5_000)
      assert :ok = Task.await(t3, 5_000)
      wait_until(fn -> Isolator.stats(iso).active == 0 end)
    end

    test "Contracts.compile_tool_definition/2 and validate_tool_arguments/3 isolate exponential schemas" do
      parent = self()
      handler_id = "ab-data-tool-isolated-#{ID.new!()}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:ab, :data, :schema, :isolated],
          fn _event, _m, meta, _cfg -> send(parent, {:isolated_op, meta.operation}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # 20-level doubling allOf DAG: fits structural limits, evaluates leaf >1M times.
      defs_20 =
        Map.new(0..19, fn i ->
          next_ref = "#/$defs/d#{i + 1}"
          {"d#{i}", %{"allOf" => [%{"$ref" => next_ref}, %{"$ref" => next_ref}]}}
        end)
        |> Map.put("d20", %{"type" => "object", "properties" => %{"x" => %{"type" => "integer"}}})

      tool_def_20 = %{
        "name" => "fanout.tool",
        "description" => "Exponential fanout schema.",
        "input_schema" => %{"$defs" => defs_20, "$ref" => "#/$defs/d0"}
      }

      assert {:ok, %{input_schema: compiled_20}} = Contracts.compile_tool_definition(tool_def_20)
      assert_received {:isolated_op, :compile}

      assert {:error, reason} =
               Contracts.validate_tool_arguments(
                 compiled_20,
                 %{"x" => "not-an-integer"},
                 timeout: 100,
                 max_heap_words: 200_000
               )

      assert reason in [:timeout, :heap_limit_exceeded]
      assert_received {:isolated_op, :validate}
    end

    test "caps combinator error trees before passing them to JSV normalization" do
      caller_sup = start_supervised!({Task.Supervisor, []}, id: :trace_callers)
      session = :trace.session_create(:ab_data_trim_errors, self(), [])
      assert 1 = :trace.function(session, {JSV, :normalize_error, 2}, true, [])

      try do
        for operator <- ["allOf", "anyOf", "oneOf"] do
          defs =
            Map.new(0..9, fn i ->
              next_ref = %{"$ref" => "#/$defs/d#{i + 1}"}
              {"d#{i}", %{operator => [next_ref, next_ref]}}
            end)
            |> Map.put("d10", %{"type" => "integer"})

          compiled = Schema.compile!(%{"$defs" => defs, "$ref" => "#/$defs/d0"})

          assert {:error, %JSV.ValidationError{errors: untrimmed}} =
                   JSV.validate("bad", compiled.root)

          assert raw_error_count(untrimmed) >= 1_024

          task =
            Task.Supervisor.async_nolink(caller_sup, fn ->
              receive do
                :validate -> Schema.validate(compiled, "bad", max_errors: 5)
              after
                2_000 -> exit(:test_deadline)
              end
            end)

          pid = task.pid
          assert 1 = :trace.process(session, pid, true, [:call])
          send(pid, :validate)

          assert_receive {:trace, ^pid, :call,
                          {JSV, :normalize_error, [%JSV.ValidationError{errors: raw}, _opts]}},
                         1_000

          assert raw_error_count(raw) <= 20
          assert {:error, capped} = Task.await(task, 1_000)
          assert length(capped) == 5
        end
      after
        :trace.session_destroy(session)
      end
    end

    test "built-in contracts compile at startup, so concurrent callers never compile" do
      parent = self()
      handler_id = "ab-data-cold-contract-#{ID.new!()}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:ab, :data, :schema, :compile],
          fn _event, _m, _meta, _cfg -> send(parent, :compiled) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      contracts =
        1..16
        |> Task.async_stream(fn _ -> Contracts.compiled(:tool_call) end, max_concurrency: 16)
        |> Enum.map(fn {:ok, {:ok, c}} -> c end)

      assert length(Enum.uniq(contracts)) == 1

      ids =
        1..16
        |> Task.async_stream(fn _ -> ID.new!() end, max_concurrency: 16)
        |> Enum.map(fn {:ok, id} -> id end)

      assert length(Enum.uniq(ids)) == 16
      refute_received :compiled
    end
  end

  describe "Telemetry coverage across success and failure paths without secret leakage" do
    test "emits all documented telemetry events on success and error without leaking secrets", %{
      tmp_dir: root,
      faults: faults,
      sleep_fn: sleep_fn,
      win_os: win_os
    } do
      parent = self()
      handler_id = "ab-data-weather-telemetry-#{ID.new!()}"

      :ok =
        :telemetry.attach_many(
          handler_id,
          Telemetry.events(),
          fn event, measurements, metadata, _config ->
            send(parent, {:telemetry_event, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      secret = "super-secret-token-value"
      {:ok, encoded} = JSON.encode(%{"token" => secret})
      {:ok, _decoded} = JSON.decode(encoded)
      {:error, _} = JSON.decode("{bad:" <> secret)
      {:error, _} = JSON.encode({:bad, secret})

      {:ok, compiled} = Schema.compile(%{"type" => "object"})
      :ok = Schema.validate(compiled, %{"ok" => true})
      {:error, _} = Schema.compile(%{"$ref" => "#/$defs/missing", "description" => secret})
      {:ok, _} = Schema.compile_isolated(%{"type" => "string"})

      {:ok, _} =
        Contracts.validate_plugin_result(%{
          "schema_version" => 1,
          "plugin" => "native",
          "status" => "unknown"
        })

      {:error, _} =
        Contracts.validate_plugin_result(%{
          "schema_version" => 1,
          "plugin" => secret,
          "status" => "completed"
        })

      {:ok, store} =
        Disk.open(Path.join(root, "tel"),
          fs: FaultFS,
          sleep_fn: sleep_fn,
          os_family: win_os,
          max_retries: 1
        )

      set_faults(faults, %{link: [{:error, :ebusy}]})
      {:ok, %{digest: digest}} = BlobStore.put_stream(store, [secret])
      {:ok, ^secret} = BlobStore.get(store, digest)
      :ok = BlobStore.verify(store, digest)

      {:ok, _} =
        BlobStore.reduce_verified(store, digest, 0, fn c, n -> {:cont, n + byte_size(c)} end)

      :ok = BlobStore.delete(store, digest)
      {:ok, 0} = Disk.prune_tmp(store)

      # Trigger cleanup_failed telemetry on an unremovable temp file during failed stream.
      set_faults(faults, %{write: [{:error, :enospc}], rm: [{:error, :eio}]})

      capture_log(fn ->
        {:error, :enospc} = BlobStore.put_stream(store, [secret])
      end)

      set_faults(faults, %{})
      {:ok, _} = Disk.prune_tmp(store)

      received = drain_events([])
      seen_names = received |> Enum.map(&elem(&1, 0)) |> MapSet.new()

      for expected_event <- Telemetry.events() do
        assert MapSet.member?(seen_names, expected_event),
               "expected telemetry event #{inspect(expected_event)} to be emitted"
      end

      for {_event, measurements, metadata} <- received do
        if Map.has_key?(measurements, :duration) do
          assert is_integer(measurements.duration) and measurements.duration >= 0
        end

        refute inspect(metadata) =~ secret
      end
    end
  end

  def pause_validation(_event, _measurements, _metadata, test) do
    send(test, :validation_paused)

    receive do
      :never -> :ok
    after
      4_000 -> :ok
    end
  end

  defp raw_error_count(errors) do
    Enum.reduce(errors, 0, fn %JSV.Validator.Error{args: args}, count ->
      nested = Keyword.get(args, :invalidated, [])
      count + 1 + Enum.sum(Enum.map(nested, fn {_index, branch} -> raw_error_count(branch) end))
    end)
  end

  defp wait_until(pred) do
    wait_until_deadline(pred, System.monotonic_time(:millisecond) + 1_000)
  end

  defp wait_until_deadline(pred, deadline) do
    cond do
      pred.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition did not become true in time")

      true ->
        :erlang.yield()
        wait_until_deadline(pred, deadline)
    end
  end

  defp drain_events(acc) do
    receive do
      {:telemetry_event, event, measurements, metadata} ->
        drain_events([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
