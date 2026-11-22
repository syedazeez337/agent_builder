defmodule AB.Platform.RetryTest do
  use ExUnit.Case, async: true

  alias AB.Platform.Retry

  test "delays double up to the cap and a terminal error ends the retry sequence" do
    for reason <- [:eacces, :ebusy, :eacces, :enoent] do
      send(self(), {:result, {:error, reason}})
    end

    action = fn ->
      receive do
        {:result, result} -> result
      after
        0 -> flunk("unexpected retry")
      end
    end

    sleep = fn delay -> send(self(), {:slept, delay}) end
    report = fn reason, attempt, delay -> send(self(), {:retrying, reason, attempt, delay}) end

    assert {:error, :enoent} = Retry.run(action, [:eacces, :ebusy], 8, 100, sleep, report)

    for expected <- [{:eacces, 1, 100}, {:ebusy, 2, 200}, {:eacces, 3, 250}] do
      assert_received {:retrying, reason, attempt, delay}
      assert {reason, attempt, delay} == expected
      assert_received {:slept, ^delay}
    end

    refute_received {:retrying, _, _, _}
    refute_received {:slept, _}
  end
end
