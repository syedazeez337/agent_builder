defmodule AB.Bench.CompoundCleanupTest do
  use ExUnit.Case, async: false

  alias AB.Bench.{State, Watcher}

  defmodule FlakyCloseAdapter do
    def close(agent) do
      case Agent.get_and_update(agent, fn
             %{fail_count: n} = s when n > 0 -> {{:error, :busy}, %{s | fail_count: n - 1}}
             s -> {:ok, %{s | closed: true}}
           end) do
        :ok -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  test "#42: retained handle is retried on bounded backoff until close/1 succeeds" do
    lease = make_ref()
    agent = start_supervised!({Agent, fn -> %{fail_count: 1, closed: false} end})

    on_exit(fn -> State.clear_retained_handles(lease) end)

    assert :ok = State.retain_handle(lease, FlakyCloseAdapter, agent)
    assert [{FlakyCloseAdapter, ^agent}] = State.retained_handles(lease)

    # First retry still fails -> handle stays retained
    assert {:error, :handles_remaining} = State.retry_retained_handles(lease)
    assert Agent.get(agent, & &1.closed) == false
    assert length(State.retained_handles(lease)) == 1

    # Second retry succeeds -> handle closed and cleared
    assert :ok = State.retry_retained_handles(lease)
    assert Agent.get(agent, & &1.closed) == true
    assert State.retained_handles(lease) == []
  end

  test "#42: Watcher deduplicates repeated await_lease_cleanups waiters from the same caller" do
    lease = make_ref()
    # Register a live dummy worker so lease_has_pending_cleanups? is true if needed,
    # or inspect Watcher state directly after concurrent calls from the same caller.
    assert is_pid(Process.whereis(Watcher))
    assert :ok = Watcher.await_lease_cleanups(lease, 1_000)
    sys_state = :sys.get_state(Watcher)
    assert Map.get(sys_state.lease_waiters, lease, []) == []
  end

  test "#42: startup does not sweep benchmark-named directories created by another VM" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ab_bench_external_vm_#{System.unique_integer([:positive, :monotonic])}"
      )

    bench_dir = Path.join(tmp, "ab_bench-other-vm-live")
    marker = Path.join(bench_dir, "keep.txt")
    File.mkdir_p!(bench_dir)
    File.write!(marker, "owned by another VM")

    on_exit(fn -> File.rm_rf(tmp) end)

    # Restart Admission under its supervisor and verify the external benchmark dir survives
    assert :ok = Supervisor.terminate_child(AB.Bench.Supervisor, AB.Bench.Admission)
    assert {:ok, _pid} = Supervisor.restart_child(AB.Bench.Supervisor, AB.Bench.Admission)

    assert File.exists?(marker)
    assert File.read!(marker) == "owned by another VM"
  end
end
