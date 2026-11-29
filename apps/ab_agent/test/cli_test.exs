defmodule AB.Agent.CLITest do
  use ExUnit.Case

  alias Mix.Tasks.Ab.Agent, as: CLI

  test "stops waiting when the run process dies without a result" do
    pid = stopped_process()

    assert_raise Mix.Error, ~r/run_stopped/, fn ->
      CLI.await_run(AB.Data.ID.new!(), pid, nil, deadline())
    end
  end

  test "stops waiting when Ctrl+C finds the run already stopped" do
    pid = stopped_process()
    terminal = make_ref()
    send(self(), {:io_reply, terminal, <<3>>})

    assert_raise Mix.Error, ~r/not_running/, fn ->
      CLI.await_run(AB.Data.ID.new!(), pid, terminal, deadline())
    end
  end

  defp stopped_process do
    pid =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :stop -> :ok
           after
             5_000 -> exit(:test_timeout)
           end
         end}
      )

    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    pid
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 500
end
