defmodule AB.HTTP.SessionStoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AB.HTTP.Session
  alias AB.HTTP.SessionStore
  alias AB.Observe.Clock
  alias AB.Observe.Fault
  alias AB.Observe.Label
  alias AB.Observe.Telemetry.Collector

  defp start_clock(opts \\ []) do
    server = start_supervised!({Clock.Test, opts}, id: make_ref())
    Clock.Test.clock(server)
  end

  defp start_store(opts \\ []) do
    opts = Keyword.put_new(opts, :sweep_interval_ms, nil)
    start_supervised!({SessionStore, opts}, id: make_ref())
  end

  describe "validation and failure cases" do
    test "rejects invalid start options" do
      for bad <- [
            [max_sessions: 0],
            [max_sessions: -5],
            [default_ttl_ms: 0],
            [default_ttl_ms: :bad],
            [sweep_interval_ms: 0],
            [max_heap_words: 0],
            [clock: :not_a_clock],
            [id: String.duplicate("x", 129)],
            [table: :not_a_ref],
            [unknown: true]
          ] do
        assert {:error, :invalid_options} = SessionStore.start_link(bad)
      end
    end

    test "rejects invalid issue options" do
      store = start_store()

      for bad <- [
            [ttl_ms: 0],
            [ttl_ms: :bad],
            [byte_length: 8],
            [byte_length: 200],
            [metadata: :not_a_map],
            [unknown: true]
          ] do
        assert {:error, :invalid_options} = SessionStore.issue(store, bad)
      end
    end

    test "rejects missing, wrong, truncated and extended tokens" do
      store = start_store()
      assert {:ok, token, _session} = SessionStore.issue(store)
      assert {:ok, handle} = SessionStore.handle(store)

      truncated = binary_part(token, 0, byte_size(token) - 1)

      for bad <- [nil, "", "wrong-token", truncated, token <> "x", 123] do
        assert {:error, :invalid_token} = SessionStore.verify(store, bad)
        assert {:error, :invalid_token} = SessionStore.verify(handle, bad)
      end
    end

    test "rejects revoked tokens and supports revocation by token, id and revoke_all" do
      store = start_store()
      assert {:ok, tok1, sess1} = SessionStore.issue(store)
      assert {:ok, tok2, sess2} = SessionStore.issue(store)
      assert {:ok, tok3, _sess3} = SessionStore.issue(store)

      assert :ok = SessionStore.revoke(store, tok1)
      assert :ok = SessionStore.revoke(store, tok1)
      assert {:error, :invalid_token} = SessionStore.verify(store, tok1)

      assert :ok = SessionStore.revoke(store, {:id, sess2.id})
      assert {:error, :invalid_token} = SessionStore.verify(store, tok2)
      assert {:ok, %Session{}} = SessionStore.verify(store, tok3)
      refute sess1.id == sess2.id

      assert :ok = SessionStore.revoke_all(store)
      assert {:error, :invalid_token} = SessionStore.verify(store, tok3)
      assert {:ok, 0} = SessionStore.count(store)
    end
  end

  describe "monotonic expiration and clock jumps (W7)" do
    test "expires on monotonic time and ignores wall-clock jumps" do
      clock = start_clock()
      store = start_store(clock: clock, default_ttl_ms: 5_000)
      assert {:ok, handle} = SessionStore.handle(store)
      assert {:ok, token, %Session{expires_at_ms: 5_000}} = SessionStore.issue(store)

      # Large forward and backward system clock jumps must not expire the token.
      assert :ok = Clock.Test.jump(clock, 3_600_000)
      assert {:ok, %Session{}} = SessionStore.verify(handle, token)
      assert :ok = Clock.Test.jump(clock, -7_200_000)
      assert {:ok, %Session{}} = SessionStore.verify(handle, token)

      # Just before monotonic deadline: still valid.
      assert :ok = Clock.Test.advance(clock, 4_999)
      assert {:ok, %Session{}} = SessionStore.verify(handle, token)

      # At monotonic deadline: immediately expired.
      assert :ok = Clock.Test.advance(clock, 1)
      assert {:error, :expired_token} = SessionStore.verify(handle, token)
      assert {:error, :expired_token} = SessionStore.verify(store, token)
      assert {:ok, []} = SessionStore.list(store)
      assert {:ok, 0} = SessionStore.count(store)
    end

    test "periodic sweep removes expired sessions via injectable clock" do
      clock = start_clock()
      ref = Collector.attach([[:ab, :http, :session, :swept]])
      on_exit(fn -> Collector.detach(ref) end)

      store = start_store(clock: clock, default_ttl_ms: 1_000, sweep_interval_ms: 2_000)
      assert :ok = Clock.Test.await_pending(clock, 1)
      assert {:ok, _token, _session} = SessionStore.issue(store)

      assert :ok = Clock.Test.advance(clock, 2_000)

      assert {:ok, {[:ab, :http, :session, :swept], %{count: 1}, %{rung: 14}}} =
               Collector.next(ref, 1_000)

      assert {:ok, 0} = SessionStore.sweep(store)
    end
  end

  describe "capacity bounds and concurrency (W8)" do
    test "enforces max_sessions and reclaims expired entries before rejecting" do
      clock = start_clock()
      store = start_store(clock: clock, max_sessions: 2, default_ttl_ms: 1_000)

      assert {:ok, _tok1, _} = SessionStore.issue(store)
      assert {:ok, _tok2, _} = SessionStore.issue(store)
      assert {:error, :max_sessions_reached} = SessionStore.issue(store)

      # Advancing past TTL allows the next issue to sweep expired slots.
      assert :ok = Clock.Test.advance(clock, 1_000)
      assert {:ok, tok3, _} = SessionStore.issue(store, ttl_ms: :infinity)
      assert {:ok, %Session{}} = SessionStore.verify(store, tok3)
    end

    test "verifies concurrently through lock-free ETS handle" do
      store = start_store()
      assert {:ok, handle} = SessionStore.handle(store)
      assert {:ok, token, session} = SessionStore.issue(store, metadata: %{role: :viewer})

      results =
        1..24
        |> Task.async_stream(
          fn _ -> SessionStore.verify(handle, token) end,
          max_concurrency: 12,
          timeout: 5_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, fn
               {:ok, {:ok, %Session{id: id, metadata: %{role: :viewer}}}} -> id == session.id
               _ -> false
             end)
    end
  end

  describe "restart survival, labels and secret hygiene (W1)" do
    test "sessions survive a SessionStore crash when backed by a supervisor-owned ETS table" do
      table = :ets.new(:test_sessions, [:set, :public, read_concurrency: true])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)

      name = {:via, Registry, {AB.HTTP.Registry, {:test_store, make_ref()}}}

      child = {SessionStore, name: name, id: "crash-test", table: table, sweep_interval_ms: nil}

      sup_spec = %{
        id: make_ref(),
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[child], [strategy: :one_for_one, max_restarts: 5, max_seconds: 5]]}
      }

      sup = start_supervised!(sup_spec)

      assert {:ok, token, session} = SessionStore.issue(name)
      assert {:ok, handle} = SessionStore.handle(name)

      old_pid = GenServer.whereis(name)
      assert Label.get(old_pid) == {:ab, :http_session_store, "crash-test"}

      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 1_000

      # Direct handle verification continues working without interruption.
      session_id = session.id
      assert {:ok, %Session{id: ^session_id}} = SessionStore.verify(handle, token)

      new_pid = await_restarted_pid(name, old_pid, System.monotonic_time(:millisecond) + 2_000)
      assert is_pid(new_pid) and new_pid != old_pid
      assert Process.alive?(sup)
      assert {:ok, %Session{}} = SessionStore.verify(new_pid, token)
    end

    test "never stores or logs plaintext tokens in state, ETS, sessions or telemetry" do
      ref =
        Collector.attach([
          [:ab, :http, :session, :issued],
          [:ab, :http, :session, :revoked]
        ])

      on_exit(fn -> Collector.detach(ref) end)

      store = start_store(id: "secret-check")
      assert {:ok, handle} = SessionStore.handle(store)

      {token, session, logs} =
        with_log(fn ->
          {:ok, token, session} = SessionStore.issue(store)
          assert {:ok, ^session} = SessionStore.verify(store, token)
          assert :ok = SessionStore.revoke(store, token)
          {token, session}
        end)
        |> then(fn {{token, session}, logs} -> {token, session, logs} end)

      state_dump = inspect(:sys.get_state(store), limit: :infinity)
      ets_dump = inspect(:ets.tab2list(handle.table), limit: :infinity)
      session_dump = inspect(session, limit: :infinity)
      telemetry_dump = inspect(Collector.flush(ref), limit: :infinity)

      refute String.contains?(state_dump, token)
      refute String.contains?(ets_dump, token)
      refute String.contains?(session_dump, token)
      refute String.contains?(logs, token)
      refute String.contains?(telemetry_dump, token)
    end

    test "handle recovers after standalone named SessionStore crash (W1)" do
      name = {:via, Registry, {AB.HTTP.Registry, {:standalone_store, make_ref()}}}
      child = {SessionStore, name: name, id: "standalone-crash", sweep_interval_ms: nil}

      sup_spec = %{
        id: make_ref(),
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[child], [strategy: :one_for_one, max_restarts: 5, max_seconds: 5]]}
      }

      _sup = start_supervised!(sup_spec)
      assert {:ok, old_token, _} = SessionStore.issue(name)
      assert {:ok, handle} = SessionStore.handle(name)
      assert handle.store == name

      old_pid = GenServer.whereis(name)
      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 1_000

      _new_pid = await_restarted_pid(name, old_pid, System.monotonic_time(:millisecond) + 2_000)

      # Stale ETS table falls back to the restarted named store instead of permanently returning :store_unavailable.
      assert {:error, :invalid_token} = SessionStore.verify(handle, old_token)
      assert {:ok, new_token, new_session} = SessionStore.issue(name)
      assert {:ok, ^new_session} = SessionStore.verify(handle, new_token)
    end

    test "handle(pid) on a :via named SessionStore still falls back after crash (W1)" do
      name = {:via, Registry, {AB.HTTP.Registry, {:via_pid_store, make_ref()}}}
      child = {SessionStore, name: name, id: "via-pid-crash", sweep_interval_ms: nil}

      sup_spec = %{
        id: make_ref(),
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[child], [strategy: :one_for_one, max_restarts: 5, max_seconds: 5]]}
      }

      _sup = start_supervised!(sup_spec)
      old_pid = GenServer.whereis(name)
      assert {:ok, handle} = SessionStore.handle(old_pid)
      assert handle.store == name

      mon = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 1_000
      _new_pid = await_restarted_pid(name, old_pid, System.monotonic_time(:millisecond) + 2_000)

      assert {:ok, new_token, new_session} = SessionStore.issue(name)
      assert {:ok, ^new_session} = SessionStore.verify(handle, new_token)
    end

    test "expired register deadline refuses to consume session capacity (W8)" do
      store = start_store(max_sessions: 1)
      past_deadline = System.monotonic_time(:millisecond) - 10
      digest = AB.HTTP.Token.digest(AB.HTTP.Token.generate())

      assert {:error, :store_unavailable} =
               GenServer.call(store, {:register, digest, :default, %{}, past_deadline}, 1_000)

      assert {:ok, 0} = SessionStore.count(store)
      assert {:ok, _token, _session} = SessionStore.issue(store)
    end

    test "does not strand an unacknowledged session when killed by PID after ETS insert (W1)" do
      table = :ets.new(:strand_test_sessions, [:set, :public, read_concurrency: true])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)

      store_id = "strand-#{System.unique_integer([:positive])}"

      child =
        {SessionStore,
         id: store_id,
         table: table,
         max_sessions: 1,
         default_ttl_ms: :infinity,
         sweep_interval_ms: nil}

      sup_spec = %{
        id: make_ref(),
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[child], [strategy: :one_for_one, max_restarts: 5, max_seconds: 5]]}
      }

      sup = start_supervised!(sup_spec)
      [{_, old_pid, :worker, _}] = Supervisor.which_children(sup)
      assert is_pid(old_pid)

      fault_ref =
        Fault.crash_at([:http, :session_store, :after_insert], :kill,
          times: 1,
          scope: :global,
          when: fn meta -> meta[:store_id] == store_id end
        )

      on_exit(fn -> Fault.clear(fault_ref) end)

      mon = Process.monitor(old_pid)
      assert {:error, :store_unavailable} = SessionStore.issue(old_pid)
      assert Fault.hits(fault_ref) == 1
      assert_receive {:DOWN, ^mon, :process, ^old_pid, :killed}, 1_000

      new_pid =
        await_restarted_child_pid(sup, old_pid, System.monotonic_time(:millisecond) + 2_000)

      assert {:ok, 0} = SessionStore.count(new_pid)
      assert {:ok, token, %Session{}} = SessionStore.issue(new_pid)
      assert {:ok, %Session{}} = SessionStore.verify(new_pid, token)
    end

    test "isolates shared ETS namespaces even when namespace is :_ or :\"$1\"" do
      table = :ets.new(:wildcard_ns_sessions, [:set, :public, read_concurrency: true])
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)

      wild = start_store(table: table, namespace: :_, max_sessions: 1)
      var = start_store(table: table, namespace: :"$1", max_sessions: 1)
      other = start_store(table: table, namespace: "other", max_sessions: 1)

      assert {:ok, tok_wild, _} = SessionStore.issue(wild)
      assert {:ok, tok_var, _} = SessionStore.issue(var)
      assert {:ok, tok_other, _} = SessionStore.issue(other)

      assert :ok = SessionStore.revoke_all(wild)
      assert {:error, :invalid_token} = SessionStore.verify(wild, tok_wild)
      assert {:ok, %Session{}} = SessionStore.verify(var, tok_var)
      assert {:ok, %Session{}} = SessionStore.verify(other, tok_other)

      assert :ok = SessionStore.revoke_all(var)
      assert {:error, :invalid_token} = SessionStore.verify(var, tok_var)
      assert {:ok, %Session{}} = SessionStore.verify(other, tok_other)
    end
  end

  defp await_restarted_child_pid(sup, old_pid, deadline) do
    found =
      case Supervisor.which_children(sup) do
        [{_, pid, :worker, _}] when is_pid(pid) and pid != old_pid -> pid
        _ -> nil
      end

    if is_pid(found) do
      found
    else
      if System.monotonic_time(:millisecond) < deadline do
        receive do
        after
          5 -> await_restarted_child_pid(sup, old_pid, deadline)
        end
      else
        flunk("SessionStore child did not restart before deadline")
      end
    end
  end

  defp await_restarted_pid(name, old_pid, deadline) do
    case GenServer.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          receive do
          after
            5 -> await_restarted_pid(name, old_pid, deadline)
          end
        else
          flunk("SessionStore did not restart before deadline")
        end
    end
  end
end
