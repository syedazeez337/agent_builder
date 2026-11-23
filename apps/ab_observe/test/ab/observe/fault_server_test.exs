defmodule AB.Observe.Fault.ServerTest do
  # Kills the shared fault server, so it must not run beside async tests.
  use ExUnit.Case, async: false

  alias AB.Observe.Fault

  test "a restarted server rebuilds its index from the fault table" do
    name = [:fault_server_test, :restart]
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           ref = Fault.error_at(name, :kept, scope: :owner)
           {:error, :kept} = Fault.point(name)
           send(test, {:ref, ref})

           receive do
             :exit -> :ok
           after
             1_000 -> exit(:test_timeout)
           end
         end}
      )

    assert_receive {:ref, owned}
    assert Fault.hits(owned) == 1
    global = Fault.error_at(name, :global, scope: :global)
    on_exit(fn -> Fault.clear(global) end)

    old = Process.whereis(Fault.Server)
    monitor = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^old, :killed}

    new = wait_for_restart(old)
    assert new != old

    # Rules survived the crash and are still known to the new server.
    assert Fault.point(name) == {:error, :global}
    assert Fault.hits(global) == 1
    assert Fault.hits(owned) == 1

    # The new server monitors the old owner again and cleans up after it.
    owner_monitor = Process.monitor(owner)
    send(owner, :exit)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, _}
    assert eventually(fn -> Fault.hits(owned) == 0 end)

    Fault.clear(global)
    assert :persistent_term.get({Fault, name}, []) == []
  end

  test "clear_all erases each point once even when it has several rules" do
    first = [:fault_server_test, :a]
    second = [:fault_server_test, :b]
    a = Fault.error_at(first, :x, scope: :global)
    another = Fault.error_at(first, :z, scope: :global)
    Fault.error_at(second, :y)

    server = Process.whereis(Fault.Server)
    session = :trace.session_create(:fault_clear_all, self(), [])

    try do
      :trace.process(session, server, true, [:call])
      :trace.function(session, {:persistent_term, :put, 2}, true, [])
      :trace.function(session, {:persistent_term, :erase, 1}, true, [])
      assert :ok = Fault.clear_all()

      delivered = :trace.delivered(session, server)
      assert_receive {:trace_delivered, ^server, ^delivered}, 1_000
      assert_received {:trace, ^server, :call, {:persistent_term, :erase, [{Fault, ^first}]}}
      assert_received {:trace, ^server, :call, {:persistent_term, :erase, [{Fault, ^second}]}}
      refute_received {:trace, ^server, :call, {:persistent_term, _, _}}
    after
      :trace.session_destroy(session)
    end

    assert Fault.point(first) == :ok
    assert Fault.point(second) == :ok
    assert Fault.hits(a) == 0
    assert Fault.hits(another) == 0
    assert :persistent_term.get({Fault, first}, []) == []
  end

  test "stray messages do not crash the shared server" do
    server = Process.whereis(Fault.Server)
    name = [:fault_server_test, :stray]
    ref = Fault.error_at(name, :still_here)
    on_exit(fn -> Fault.clear(ref) end)

    send(server, :unexpected)
    send(server, {:DOWN, make_ref(), :process, self(), :normal})
    assert {:error, :still_here} = Fault.point(name)
    assert Fault.hits(ref) == 1
    assert Process.whereis(Fault.Server) == server
  end

  defp wait_for_restart(old, attempts \\ 1_000) do
    case Process.whereis(Fault.Server) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ when attempts > 0 ->
        # The application supervisor restarts the server; asking it for its
        # children waits until it has handled the exit.
        _ = GenServer.call(AB.Observe.Supervisor, :which_children, 1_000)
        wait_for_restart(old, attempts - 1)
    end
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        _ = :sys.get_state(Fault.Server, 1_000)
        eventually(fun, attempts - 1)
    end
  end
end
