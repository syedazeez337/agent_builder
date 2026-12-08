defmodule AB.TeamTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Team
  alias AB.Team.{DAG, Ownership, Run, Verdict}
  alias AB.Workspace.Receipt

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ab_team_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, root: tmp}
  end

  defp valid_receipt(head) do
    {:ok, receipt} = Receipt.new(head, ["mix test"], :passed)
    receipt
  end

  test "Rung 18 Done-when: two workers with disjoint ownership complete a frozen plan, objection handled, verdict is gate evidence",
       %{root: root} do
    run_id = "team-run-#{System.unique_integer([:positive])}"
    {:ok, _pid} = Team.start_run(run_id, root)
    on_exit(fn -> Team.stop_run(run_id) end)

    ownership = %{
      "worker-a" => ["apps/alpha"],
      "worker-b" => ["apps/beta"]
    }

    tasks = [
      %{id: "t1", worker: "worker-a", brief: "Implement alpha", paths: ["apps/alpha/a.ex"]},
      %{
        id: "t2",
        worker: "worker-b",
        brief: "Implement beta after alpha",
        depends_on: ["t1"],
        paths: ["apps/beta/b.ex"]
      }
    ]

    {:ok, plan1} = Team.build_plan("Ship feature X", ownership, tasks)
    assert {:ok, :plan} = Team.propose_plan(run_id, plan1)
    assert {:ok, :coordinate} = Team.begin_coordinate(run_id)

    # Worker B raises a blocker objection -> transitions back to :plan
    assert {:ok, {:plan, obj}} =
             Team.raise_objection(run_id, %{
               worker: "worker-b",
               severity: :blocker,
               reason: "Need shared contract defined first",
               target_task_id: "t2"
             })

    # Cannot re-enter :coordinate while blocker is still open
    assert {:error, :open_blockers_remaining} = Team.begin_coordinate(run_id)

    # Resolve objection, revise plan, coordinate, freeze
    assert :ok = Team.resolve_objection(run_id, obj.id, "Added explicit interface step")
    {:ok, plan2} = Team.build_plan("Ship feature X (v2)", ownership, tasks)
    assert {:ok, :plan} = Team.propose_plan(run_id, plan2)
    assert {:ok, :coordinate} = Team.begin_coordinate(run_id)
    assert {:ok, {:acknowledge, frozen}} = Team.freeze_plan(run_id)
    assert frozen.frozen? == true
    assert String.starts_with?(frozen.plan_hash, "sha256:")

    # Stale plan hash is rejected
    assert {:error, :stale_plan_hash} = Team.acknowledge(run_id, "worker-a", "sha256:wrong")

    # Both workers acknowledge -> transitions to :work
    assert {:ok, :acknowledge} = Team.acknowledge(run_id, "worker-a", frozen.plan_hash)
    assert {:ok, :work} = Team.acknowledge(run_id, "worker-b", frozen.plan_hash)

    # Illegal transition check (B4)
    assert {:error, {:invalid_transition, :work, :freeze_plan}} = Team.freeze_plan(run_id)

    # Execute DAG in parallel waves; verify execution order respects t1 -> t2
    order_agent = start_supervised!({Agent, fn -> [] end})

    runner = fn task, ctx ->
      Agent.update(order_agent, &[task.id | &1])
      assert ctx.plan_hash == frozen.plan_hash
      {:ok, %{touched_paths: task.paths, output: "done #{task.id}"}}
    end

    assert {:ok, {:verify, outcomes}} = Team.run_work(run_id, runner)
    assert outcomes["t1"].output == "done t1"
    assert outcomes["t2"].output == "done t2"
    assert Agent.get(order_agent, &Enum.reverse/1) == ["t1", "t2"]

    # Verify -> Review -> Verdict -> AB.Factory.Gate evidence!
    head = String.duplicate("a", 40)
    receipt = valid_receipt(head)
    assert {:ok, :review} = Team.verify(run_id, head, receipt)
    assert {:ok, :verdict} = Team.review(run_id, :approve, "Cross-family review approved")
    assert {:ok, {:completed, %Verdict{} = verdict}} = Team.finalize_verdict(run_id)

    assert {:ok, :ready_to_merge} = Team.evaluate_gate(verdict, "B")
    assert {:ok, :held_for_owner} = Team.evaluate_gate(verdict, "C")
    assert {:ok, :ready_to_merge} = Team.evaluate_gate(verdict, "C", head)
  end

  test "objection loop is strictly bounded and transitions to :held_for_owner", %{root: root} do
    run_id = "team-bound-#{System.unique_integer([:positive])}"
    {:ok, _pid} = Team.start_run(run_id, root, max_objection_rounds: 2)
    on_exit(fn -> Team.stop_run(run_id) end)

    ownership = %{"w1" => ["a"], "w2" => ["b"]}
    tasks = [%{id: "t1", worker: "w1", brief: "work", paths: ["a/x.ex"]}]
    {:ok, plan} = Team.build_plan("Bounded objections", ownership, tasks)

    for _round <- 1..2 do
      assert {:ok, :plan} = Team.propose_plan(run_id, plan)
      assert {:ok, :coordinate} = Team.begin_coordinate(run_id)

      assert {:ok, {:plan, obj}} =
               Team.raise_objection(run_id, %{worker: "w2", reason: "disagree"})

      assert :ok = Team.resolve_objection(run_id, obj.id, "addressed")
    end

    # 3rd blocker exceeds max_objection_rounds: 2 -> :held_for_owner
    assert {:ok, :coordinate} = Team.begin_coordinate(run_id)

    assert {:ok, {:held_for_owner, _obj}} =
             Team.raise_objection(run_id, %{worker: "w2", reason: "still blocked"})

    assert {:ok, {:held_for_owner, _}} = Team.snapshot(run_id)
  end

  test "enforces disjoint write ownership at plan time and runtime (W9, W11)", %{root: root} do
    # Ancestor/descendant overlap rejected
    assert {:error, {:overlapping_ownership, _}} =
             Ownership.validate_disjoint(%{"w1" => ["apps/a"], "w2" => ["apps/a/lib"]})

    # Case-insensitive collision rejected on Windows/macOS
    assert {:error, {:overlapping_ownership, _}} =
             Ownership.validate_disjoint(%{"w1" => ["Lib/Foo.ex"], "w2" => ["lib/foo.ex"]},
               case_sensitive: false
             )

    # Cyclic DAG rejected
    assert {:error, :cyclic_task_dag} =
             DAG.validate(
               [
                 %{id: "a", worker: "w1", brief: "a", depends_on: ["b"]},
                 %{id: "b", worker: "w1", brief: "b", depends_on: ["a"]}
               ],
               %{"w1" => ["lib"]}
             )

    # Runtime ownership violation fails the run cleanly
    run_id = "team-viol-#{System.unique_integer([:positive])}"
    {:ok, _pid} = Team.start_run(run_id, root)
    on_exit(fn -> Team.stop_run(run_id) end)

    {:ok, plan} =
      Team.build_plan(
        "Ownership guard",
        %{"w1" => ["apps/a"], "w2" => ["apps/b"]},
        [%{id: "t1", worker: "w1", brief: "edit a", paths: ["apps/a/x.ex"]}]
      )

    {:ok, :plan} = Team.propose_plan(run_id, plan)
    {:ok, :coordinate} = Team.begin_coordinate(run_id)
    {:ok, {:acknowledge, frozen}} = Team.freeze_plan(run_id)
    {:ok, :acknowledge} = Team.acknowledge(run_id, "w1", frozen.plan_hash)
    {:ok, :work} = Team.acknowledge(run_id, "w2", frozen.plan_hash)

    rogue_runner = fn _task, _ctx -> {:ok, %{touched_paths: ["apps/b/stolen.ex"]}} end

    assert {:error, {:task_failed, "t1", {:ownership_violation, "w1", "apps/b/stolen.ex"}}} =
             Team.run_work(run_id, rogue_runner)
  end

  test "W1 & W2: hard-killing the :gen_statem mid-run recovers exact persisted phase and frozen plan",
       %{root: root} do
    run_id = "team-crash-#{System.unique_integer([:positive])}"
    {:ok, pid} = Team.start_run(run_id, root)
    on_exit(fn -> Team.stop_run(run_id) end)

    {:ok, plan} =
      Team.build_plan(
        "Crash recovery",
        %{"w1" => ["apps/a"], "w2" => ["apps/b"]},
        [%{id: "t1", worker: "w1", brief: "a", paths: ["apps/a/a.ex"]}]
      )

    {:ok, :plan} = Team.propose_plan(run_id, plan)
    {:ok, :coordinate} = Team.begin_coordinate(run_id)
    {:ok, {:acknowledge, frozen}} = Team.freeze_plan(run_id)
    {:ok, :acknowledge} = Team.acknowledge(run_id, "w1", frozen.plan_hash)

    # Hard kill the :gen_statem
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

    # Wait for supervisor restart (or restart explicitly since restart: :transient restarts on :killed)
    {:ok, {phase, data}} = wait_for_run(run_id, 50)
    assert phase == :acknowledge
    assert data.plan.plan_hash == frozen.plan_hash
    assert MapSet.member?(data.acknowledgements, "w1")
  end

  property "Ownership.validate_disjoint/1 always accepts distinct top-level directories" do
    check all(
            dir_a <- StreamData.string(:alphanumeric, min_length: 2, max_length: 10),
            dir_b <- StreamData.string(:alphanumeric, min_length: 2, max_length: 10),
            String.downcase(dir_a) != String.downcase(dir_b)
          ) do
      assert {:ok, _} = Ownership.validate_disjoint(%{"w1" => [dir_a], "w2" => [dir_b]})
    end
  end

  defp wait_for_run(_run_id, 0), do: {:error, :timeout}

  defp wait_for_run(run_id, attempts) do
    case GenServer.whereis(Run.via(run_id)) do
      nil ->
        receive do
        after
          20 -> wait_for_run(run_id, attempts - 1)
        end

      _pid ->
        Team.snapshot(run_id)
    end
  end
end
