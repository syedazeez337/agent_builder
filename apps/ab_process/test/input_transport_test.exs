defmodule AB.Process.InputTransportTest do
  use ExUnit.Case, async: true

  alias AB.Process.Transport

  test "a write completes only after the native stdin acknowledgement" do
    {sender, helper} = sockets()
    payload = <<0xEF, 0, 255, 10>>
    task = write(sender, payload)

    assert {:ok, "00000004" <> ^payload} = :gen_tcp.recv(helper, 12, 1_000)
    assert Task.yield(task, 0) == nil
    assert :ok = :gen_tcp.send(helper, "WRITTEN\n")
    assert Task.await(task, 2_000) == :ok
  end

  test "closing stdin after accepting the TCP bytes fails the pending write" do
    {sender, helper} = sockets()
    task = write(sender, "x")
    assert {:ok, "00000001x"} = :gen_tcp.recv(helper, 9, 1_000)
    :gen_tcp.close(helper)

    assert {:error, reason} = Task.await(task, 2_000)
    assert reason in [:closed, :econnreset, :econnaborted]
  end

  test "resetting the input socket with a frame still unread fails the pending write" do
    {sender, helper} = sockets()
    task = write(sender, :binary.copy("x", 512 * 1024))

    assert {:ok, "00524288"} = :gen_tcp.recv(helper, 8, 1_000)
    assert :ok = :inet.setopts(helper, linger: {true, 0})
    :gen_tcp.close(helper)

    assert {:error, reason} = Task.await(task, 2_000)
    closed = [:closed, :econnreset, :econnaborted, :epipe, :enotconn, :eshutdown, :eprototype]
    assert reason in closed
  end

  test "a peer that stops acknowledging hits the write deadline" do
    {sender, helper} = sockets()
    task = write(sender, "x", 200)
    assert {:ok, "00000001x"} = :gen_tcp.recv(helper, 9, 1_000)
    assert Task.await(task, 2_000) == {:error, :timeout}
  end

  defp write(socket, data, timeout \\ 2_000) do
    supervisor = start_supervised!(Task.Supervisor)

    Task.Supervisor.async_nolink(supervisor, fn ->
      Transport.write_input(socket, data, timeout)
    end)
  end

  defp sockets do
    {:ok, listener} = Transport.listen()
    {:ok, port} = :inet.port(listener)
    {:ok, helper} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
    {:ok, sender} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)
    {sender, helper}
  end
end
