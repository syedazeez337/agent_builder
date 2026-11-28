defmodule AB.Process.RegistrationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Process.{TestFixture, Transport}

  @tag :tmp_dir
  test "registration commits only the authenticated wrapper identity", %{tmp_dir: root} do
    path = Path.join(root, "lease")
    {{input, output}, task, identity} = connect(path, "owner-token", "owner-token")
    assert {:ok, {accepted_input, accepted_output}} = Task.await(task, 3_000)
    assert File.read!(path) == identity
    :gen_tcp.close(accepted_input)
    assert {:error, :closed} = :gen_tcp.recv(input, 0, 1_000)
    :ok = :gen_tcp.send(output, <<0xEF, 0, 255>>)
    assert {:ok, <<0xEF, 0, 255>>} = :gen_tcp.recv(accepted_output, 3, 1_000)
    :gen_tcp.close(accepted_output)

    assert :ok = Transport.outcome(path, "exit 0")
    refute File.exists?(path)
    refute File.exists?(path <> ".done")
  end

  @tag :tmp_dir
  test "rejects an unauthenticated output connection before committing", %{tmp_dir: root} do
    path = Path.join(root, "lease")
    {_sockets, task, _} = connect(path, "owner-token", "owner-token", "wrong-token")
    assert {:error, :registration_failed} = Task.await(task, 3_000)
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "does not publish a lease for a dead worker", %{tmp_dir: root} do
    path = Path.join(root, "lease")
    dead = start_supervised!({Agent, fn -> nil end})
    ref = Process.monitor(dead)
    :ok = stop_supervised(Agent)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}

    {_sockets, task, _} = connect(path, "token", "token", "token", dead)
    assert {:error, :registration_failed} = Task.await(task, 3_000)
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "rejects an unauthenticated connection without publishing a lease", %{tmp_dir: root} do
    path = Path.join(root, "lease")
    {_socket, task, _} = connect(path, "owner-token", "wrong-token")
    assert {:error, :registration_failed} = Task.await(task, 3_000)
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "refuses to launch through a conflicting or unwritable ledger", %{tmp_dir: root} do
    existing = Path.join(root, "lease")
    File.write!(existing, "previous")
    {_socket, task, _} = connect(existing, "token", "token")
    assert {:error, {:state_file, :eexist}} = Task.await(task, 3_000)
    assert File.read!(existing) == "previous"

    {_socket, task, _} = connect(Path.join(existing, "lease"), "token", "token")
    assert {:error, {:state_file, _}} = Task.await(task, 3_000)
  end

  property "a launch field containing NUL is rejected before opening a helper" do
    base = TestFixture.elixir("")

    check all(prefix <- string(:alphanumeric), suffix <- string(:alphanumeric)) do
      assert {:error, :invalid_launch} =
               Transport.encode(%{base | args: [prefix <> <<0>> <> suffix]}, 1024)
    end
  end

  defp connect(path, expected, sent, output_token \\ nil, owner \\ self()) do
    id = Transport.id()
    pid = System.pid()
    identity = "#{pid}\nstart time\nprocess helper #{id}\n"

    {:ok, listener} = Transport.listen()
    {:ok, {_, number}} = :inet.sockname(listener)

    task =
      Task.Supervisor.async_nolink(AB.Process.Tasks, fn ->
        Transport.register(listener, owner, expected, path, String.to_integer(pid), id)
      end)

    {:ok, input} = :gen_tcp.connect({127, 0, 0, 1}, number, [:binary, active: false], 2_000)
    :ok = :gen_tcp.send(input, [sent, "\n", identity])
    {:ok, output} = :gen_tcp.connect({127, 0, 0, 1}, number, [:binary, active: false], 2_000)
    :ok = :gen_tcp.send(output, [output_token || expected, "\n"])
    {{input, output}, task, identity}
  end
end
