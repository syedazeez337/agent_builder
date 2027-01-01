defmodule AB.Agent.CompletionTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Completion

  test "accepts when disabled or no tools executed" do
    assert :accept = Completion.evaluate(Completion.initial(false), 60_000)
    assert :accept = Completion.evaluate(Completion.initial(true), 60_000)
  end

  test "intercepts premature completion after a failed tool call and bounds to 1 nudge" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("bash", false)

    assert {:verify, updated, nudge} = Completion.evaluate(state, 60_000)
    assert nudge =~ "last tool call failed"
    assert updated["nudges"] == 1

    # Second attempt is accepted so we never loop infinitely.
    assert :accept = Completion.evaluate(updated, 60_000)
  end

  test "intercepts unverified file mutation and accepts after fresh verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)

    assert {:verify, _updated, nudge} = Completion.evaluate(mutated, 60_000)
    assert nudge =~ "modified files without running a fresh verification"

    verified = Completion.record_tool(mutated, "bash", true)
    assert :accept = Completion.evaluate(verified, 60_000)
  end

  test "invalidates earlier verification when a later edit occurs" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)
      |> Completion.record_tool("bash", true)
      |> Completion.record_tool("write_file", true)

    assert {:verify, _, _} = Completion.evaluate(state, 60_000)
  end

  test "respects low remaining wall-time deadline" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("bash", false)

    assert :accept = Completion.evaluate(state, 10_000)
  end

  test "read_file, search, and background bash do not count as post-mutation verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)

    after_read = Completion.record_tool(mutated, "read_file", true, %{"path" => "a.ex"})
    assert {:verify, _, _} = Completion.evaluate(after_read, 60_000)

    after_search = Completion.record_tool(mutated, "search", true, %{"query" => "foo"})
    assert {:verify, _, _} = Completion.evaluate(after_search, 60_000)

    after_bg =
      Completion.record_tool(mutated, "bash", true, %{"command" => "pytest", "background" => true})

    assert {:verify, _, _} = Completion.evaluate(after_bg, 60_000)

    after_verify = Completion.record_tool(mutated, "bash", true, %{"command" => "pytest"}, 0)
    assert :accept = Completion.evaluate(after_verify, 60_000)
  end

  test "trivial shell inspection and unfinished background job waits do not count as verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true)

    after_pwd = Completion.record_tool(mutated, "bash", true, %{"command" => "pwd"}, 0)
    assert {:verify, _, _} = Completion.evaluate(after_pwd, 60_000)

    after_git_status =
      Completion.record_tool(mutated, "bash", true, %{"command" => "git status"}, 0)

    assert {:verify, _, _} = Completion.evaluate(after_git_status, 60_000)

    after_unfinished_wait =
      Completion.record_tool(
        mutated,
        "bash",
        true,
        %{"job_id" => "job_1", "job_action" => "wait"},
        nil
      )

    assert {:verify, _, _} = Completion.evaluate(after_unfinished_wait, 60_000)

    after_finished_wait =
      Completion.record_tool(
        mutated,
        "bash",
        true,
        %{"job_id" => "job_1", "job_action" => "wait"},
        0
      )

    assert :accept = Completion.evaluate(after_finished_wait, 60_000)
  end

  test "tracks modified artifact ledger including shell file writes and names unverified files" do
    state =
      Completion.initial(true)
      |> Completion.record_tool("write_file", true, %{"path" => "ars.R"})
      |> Completion.record_tool("bash", true, %{"command" => "echo 'x' > helper.py"}, 0)

    assert Completion.unverified_files(state) == ["ars.R", "helper.py"]
    assert {:verify, _, nudge} = Completion.evaluate(state, 60_000)
    assert nudge =~ "ars.R"
    assert nudge =~ "helper.py"

    verified = Completion.record_tool(state, "bash", true, %{"command" => "Rscript ars.R"}, 0)
    assert Completion.unverified_files(verified) == []
    assert :accept = Completion.evaluate(verified, 60_000)

    # Comparison operators like `x > 0` or `awk '$1 > 5'` must NOT be misclassified as file writes.
    after_cmp =
      Completion.record_tool(
        verified,
        "bash",
        true,
        %{"command" => "python3 -c 'assert 2 > 0' && awk '$1 > 5' /dev/null"},
        0
      )

    assert Completion.unverified_files(after_cmp) == []
    assert :accept = Completion.evaluate(after_cmp, 60_000)
  end

  test "triggers bounded adversarial self-audit pass and emits completion_gate telemetry" do
    test_pid = self()
    handler_id = "completion_gate_tel_#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:ab, :agent, :completion_gate, :rejected],
        [:ab, :agent, :completion_gate, :accepted]
      ],
      fn event, meas, meta, _ -> send(test_pid, {:gate_tel, event, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    state =
      Completion.initial(true, max_nudges: 2, adversarial_audit: true)
      |> Completion.record_tool("write_file", true, %{"path" => "sanitizer.py"})
      |> Completion.record_tool("bash", true, %{"command" => "python3 test_smoke.py"}, 0)
      |> Completion.record_tool("bash", true, %{"command" => "python3 test_more.py"}, 0)

    assert {:verify, after_audit_nudge, nudge} = Completion.evaluate(state, 60_000)
    assert nudge =~ "adversarial self-audit"

    assert_receive {:gate_tel, [:ab, :agent, :completion_gate, :rejected], _,
                    %{reason: :adversarial_audit_required}}

    after_adv =
      Completion.record_tool(
        after_audit_nudge,
        "bash",
        true,
        %{"command" => "python3 test_adversarial.py"},
        0
      )

    assert :accept = Completion.evaluate(after_adv, 60_000)
    assert_receive {:gate_tel, [:ab, :agent, :completion_gate, :accepted], %{nudges: 1}, _}
  end

  test "property: unexecuted mutations never pass and retries are always strictly bounded" do
    for max_nudges <- 1..3 do
      initial = Completion.initial(true, max_nudges: max_nudges, adversarial_audit: true)
      mutated = Completion.record_tool(initial, "edit_file", true, %{"path" => "a.ex"})

      # First evaluation MUST reject unexecuted mutation.
      assert {:verify, s1, _} = Completion.evaluate(mutated, 60_000)

      # Repeatedly evaluating without verifying MUST eventually accept at max_nudges.
      final_state =
        Enum.reduce(1..max_nudges, s1, fn _, acc ->
          case Completion.evaluate(acc, 60_000) do
            {:verify, next, _} -> next
            :accept -> acc
          end
        end)

      assert final_state["nudges"] <= max_nudges
      assert :accept = Completion.evaluate(final_state, 60_000)
    end
  end

  test "default user_recheck_early omits automated bracketed marker and supports 80% early trigger" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true, %{"path" => "app.py"})

    assert {:verify, _s, nudge} = Completion.evaluate(mutated, 60_000)
    refute nudge =~ "[completion_check:"

    automated =
      Completion.initial(true, mode: :automated)
      |> Completion.record_tool("edit_file", true, %{"path" => "app.py"})

    assert {:verify, _s2, auto_nudge} = Completion.evaluate(automated, 60_000)
    assert auto_nudge =~ "[completion_check:"

    # Early trigger: >20% remaining -> :noop; <=20% remaining (>=25s) -> fires once.
    assert :noop = Completion.evaluate_early(mutated, 300_000, 1_000_000)

    assert {:verify, after_early, early_msg} =
             Completion.evaluate_early(mutated, 180_000, 1_000_000)

    assert early_msg =~ "double-check your work"
    refute early_msg =~ "[completion_check:"
    assert after_early["early_triggered"] == true
    # Early time wrap-up warning must NOT disarm the normal completion gate nudge budget.
    assert after_early["nudges"] == 0
    assert {:verify, _after_gate, _} = Completion.evaluate(after_early, 150_000)
    assert :noop = Completion.evaluate_early(after_early, 150_000, 1_000_000)
  end

  test "housekeeping shell commands (chmod, grep, sed, mkdir) do not satisfy verification" do
    mutated =
      Completion.initial(true)
      |> Completion.record_tool("edit_file", true, %{"path" => "app.py"})
      |> Completion.record_tool("bash", true, %{"command" => "chmod 644 app.py"}, 0)
      |> Completion.record_tool("bash", true, %{"command" => "grep -n def app.py"}, 0)
      |> Completion.record_tool("bash", true, %{"command" => "wc -l app.py"}, 0)

    assert Completion.unverified_files(mutated) == ["app.py"]
    assert {:verify, _, msg} = Completion.evaluate(mutated, 60_000)
    assert msg =~ "app.py"
  end
end
