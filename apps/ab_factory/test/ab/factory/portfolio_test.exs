defmodule AB.Factory.PortfolioTest do
  use ExUnit.Case, async: true

  alias AB.Factory.Portfolio

  test "cascade escalates from failed Wave 1 to Wave 2 with failure brief" do
    c1 = %{id: "c1", harness: "native", worktree: "."}
    c2 = %{id: "c2", harness: "opencode", worktree: "."}
    test_pid = self()

    run_fun = fn cand, task ->
      send(test_pid, {:ran, cand.id, task})
      {:ok, %{candidate: cand.id}}
    end

    verify_fun = fn cand, _res ->
      if cand.id == "c1", do: {:error, "pytest failed on test_foo"}, else: {:ok, %{passed: true}}
    end

    assert {:ok, %{winner: ^c2, attempts: 2, proof: %{passed: true}}} =
             Portfolio.cascade("Fix bug", [c1, c2], verify_fun, run_fun: run_fun)

    assert_received {:ran, "c1", "Fix bug"}
    assert_received {:ran, "c2", escalated_task}
    assert escalated_task =~ "pytest failed on test_foo"
  end

  test "race returns first passing candidate and cancels slower losers" do
    fast = %{id: "fast", harness: "native", worktree: "."}
    slow = %{id: "slow", harness: "opencode", worktree: "."}
    test_pid = self()

    run_fun = fn cand, _task ->
      if cand.id == "slow" do
        receive do
          :never -> :ok
        after
          10_000 -> {:ok, :late}
        end
      else
        {:ok, :fast_ok}
      end
    end

    verify_fun = fn _cand, _res -> {:ok, %{passed: true}} end
    cancel_fun = fn cand -> send(test_pid, {:cancelled, cand.id}) end

    assert {:ok, %{winner: ^fast, cancelled: 1}} =
             Portfolio.race("Fix bug", [fast, slow], verify_fun,
               run_fun: run_fun,
               cancel_fun: cancel_fun,
               timeout_ms: 5_000
             )

    assert_received {:cancelled, "slow"}
  end
end
