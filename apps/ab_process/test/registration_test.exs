defmodule AB.Process.RegistrationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Platform.Files.Adapter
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

  @tag :tmp_dir
  test "warm registration rejects a full disk or denied write before dispatch", %{tmp_dir: root} do
    warm = %{controller: self(), generation: Transport.id(), identity: "7\n123\nhelper\n"}
    path = Transport.lease_path(root, Transport.id())
    tokens = {Transport.id(), Transport.id()}

    for {reason, adapter} <- [
          {:enospc, %Adapter{sync: fn _ -> {:error, :enospc} end}},
          {:eacces, %Adapter{open: fn _, _ -> {:error, :eacces} end}}
        ] do
      assert {:error, {:state_file, ^reason}} =
               Transport.register_warm(
                 nil,
                 self(),
                 tokens,
                 path,
                 Transport.id(),
                 warm,
                 1,
                 System.monotonic_time(:millisecond) + 2_000,
                 adapter: adapter,
                 retries: 0
               )

      refute File.exists?(path)
    end
  end

  @tag :tmp_dir
  test "warm data channels authenticate in both directions after intent publication", %{
    tmp_dir: root
  } do
    parent = self()
    {:ok, listener} = Transport.listen()
    {:ok, {_, port}} = :inet.sockname(listener)
    id = Transport.id()
    generation = Transport.id()
    token = Transport.id()
    proof = Transport.id()
    identity = "7\n123\nhelper\n"
    path = Transport.lease_path(root, id)

    controller =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from,
              {:launch, ^generation, ^parent, ^id, {^token, ^proof}, ^port, _}} ->
               send(parent, {:launch, File.read(path)})
               GenServer.reply(from, :ok)
           after
             2_000 -> :ok
           end
         end}
      )

    task =
      Task.Supervisor.async_nolink(AB.Process.Tasks, fn ->
        warm = %{controller: controller, generation: generation, identity: identity}

        Transport.register_warm(
          listener,
          parent,
          {token, proof},
          path,
          id,
          warm,
          port,
          System.monotonic_time(:millisecond) + 2_000
        )
      end)

    intent = "warm-v1\n#{generation}\n#{id}\n#{identity}"
    assert_receive {:launch, {:ok, ^intent}}, 2_000
    peer_options = [:binary, active: false]
    proof_frame = proof <> <<0>>

    peers =
      for _ <- 1..2 do
        assert {:ok, peer} = :gen_tcp.connect({127, 0, 0, 1}, port, peer_options, 2_000)
        assert :ok = :gen_tcp.send(peer, [token, "\n"])
        assert {:ok, ^proof_frame} = :gen_tcp.recv(peer, 33, 2_000)
        peer
      end

    assert {:ok, {_, _}} = Task.await(task, 2_000)
    Enum.each(peers, &:gen_tcp.close/1)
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
