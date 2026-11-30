defmodule AB.Tools.DispatchTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome, OperatorHold}
  alias AB.Observe.{Clock, Fault}
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools
  alias AB.Tools.{Context, Policy, Registry, Result, Untrusted}
  alias AB.Tools.Testing.{MemoryJournal, Script, ScriptedTool}

  defmodule DemoReadTool do
    use ScriptedTool,
      name: "demo.read",
      description: "Reads a file inside the worktree",
      effect_class: :read,
      path_fields: ["path"],
      input_schema: %{
        "type" => "object",
        "required" => ["path"],
        "additionalProperties" => false,
        "properties" => %{
          "path" => %{"type" => "string", "minLength" => 1},
          "note" => %{"type" => "string"}
        }
      }
  end

  defmodule DemoWriteTool do
    use ScriptedTool,
      name: "demo.write",
      description: "Writes a file inside the worktree",
      effect_class: :write,
      path_fields: ["path"]
  end

  defmodule DemoNetTool do
    use ScriptedTool,
      name: "demo.net",
      description: "Performs a network call",
      effect_class: :network
  end

  setup do
    registry = start_supervised!({Registry, max_tools: 16})
    :ok = Registry.register(registry, DemoReadTool)
    :ok = Registry.register(registry, DemoWriteTool)
    :ok = Registry.register(registry, DemoNetTool)

    task_sup = start_supervised!({Task.Supervisor, max_children: 8})
    journal_server = start_supervised!(MemoryJournal)
    {:ok, {journal, run} = bound_journal} = MemoryJournal.open_run(journal_server)
    script = start_supervised!(Script)

    unique = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "ab_tools_dispatch_#{unique}")
    {:ok, worktree} = ABPath.normalize(base)

    {:ok, worker_role} = Policy.role(:worker, path_scopes: [worktree])
    {:ok, worker} = Policy.new_actor("worker-1", worker_role)

    {:ok, context} =
      Context.new(
        run_id: run.id,
        actor: worker,
        worktree: worktree,
        credentials: %{
          model_api: "super-secret-model-token-xyz",
          forge_read: "super-secret-forge-read-xyz"
        },
        metadata: %{script: script}
      )

    {:ok,
     registry: registry,
     task_sup: task_sup,
     journal_server: journal_server,
     journal: journal,
     bound_journal: bound_journal,
     run: run,
     script: script,
     worktree: worktree,
     context: context}
  end

  test "happy path resolves path, journals intent and trust metadata, and wraps output", ctx do
    :ok = Script.enqueue(ctx.script, {:ok, "file body text"})
    {:ok, expected_path} = ABPath.resolve_within(ctx.worktree, "lib/app.ex")

    assert {:ok, %Result{intent_id: intent_id, tool: "demo.read", untrusted: true, output: out}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert ID.valid?(intent_id, "tool")
    assert %Untrusted{source: "demo.read", content: "file body text"} = out

    # Tool receives the resolved absolute target, never the raw relative path.
    assert [%{tool: "demo.read", input: %{"path" => ^expected_path}}] = Script.calls(ctx.script)

    records = MemoryJournal.records(ctx.journal_server)
    assert length(records) == 2

    [intent_rec, outcome_rec] = records
    assert %EffectIntent{id: ^intent_id, operation: "demo.read"} = intent_rec.payload
    assert %EffectOutcome{intent_id: ^intent_id, status: :succeeded} = outcome_rec.payload
    assert outcome_rec.payload.details["trust"] == "untrusted"
    assert outcome_rec.payload.details["source"] == "demo.read"
    assert is_binary(outcome_rec.payload.details["nonce"])
    assert {:ok, []} = Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
  end

  test "rejects invalid input with fixed classification and no secret leak", ctx do
    :ok = Script.enqueue(ctx.script, {:ok, "should not run"})
    events = attach_dispatch_telemetry()

    assert {:error, {:invalid_input, :schema_validation_failed}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"note" => "super-secret-model-token-xyz"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert Script.calls(ctx.script) == []
    assert MemoryJournal.records(ctx.journal_server) == []

    assert_receive {:telemetry_event, ^events, metadata}
    assert metadata.tool == "demo.read"
    assert metadata.reason == :invalid_input
    refute String.contains?(inspect(metadata), "super-secret-model-token-xyz")
  end

  test "unknown tool telemetry emits :unknown_tool, never the caller string", ctx do
    events = attach_dispatch_telemetry()

    assert {:error, {:unknown_tool, _name}} =
             Tools.dispatch(
               ctx.bound_journal,
               "super-secret-model-token-xyz",
               %{},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert_receive {:telemetry_event, ^events, metadata}
    assert metadata.tool == :unknown_tool
    assert metadata.reason == :unknown_tool
    refute String.contains?(inspect(metadata), "super-secret-model-token-xyz")
  end

  test "rejects unbound journal, bind_journal mismatch, or empty-journal run mismatch", ctx do
    assert {:error, {:invalid_dispatch, :unbound_journal}} =
             Tools.dispatch(
               ctx.journal,
               "demo.read",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    other_journal_server = start_supervised!(MemoryJournal, id: :other_journal)
    {:ok, other_bound} = MemoryJournal.open_run(other_journal_server)
    {other_journal, other_run} = other_bound

    # bind_journal/2 refuses a mismatched journal/run pair.
    assert {:error, :run_mismatch} = Tools.bind_journal(other_journal, ctx.run)
    assert {:ok, ^other_bound} = Tools.bind_journal(other_journal, other_run)

    # Even on an empty journal, manually pairing journal A with run B is rejected.
    assert {:error, :run_mismatch} =
             Tools.dispatch(
               {other_journal, ctx.run},
               "demo.read",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert {:error, :run_mismatch} =
             Tools.dispatch(
               other_bound,
               "demo.read",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert Script.calls(ctx.script) == []
    assert MemoryJournal.records(other_journal_server) == []
  end

  test "forbidden tool is refused before running or journaling", ctx do
    :ok = Script.enqueue(ctx.script, {:ok, "should never execute"})

    assert {:error, {:forbidden, {:effect_class, :network}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.net",
               %{},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert {:error, {:forbidden, {:path_outside_scope, "path"}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "../outside.txt"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    {:ok, reviewer_role} = Policy.role(:reviewer, path_scopes: [ctx.worktree])
    {:ok, reviewer} = Policy.new_actor("reviewer-1", reviewer_role)

    {:ok, reviewer_ctx} =
      Context.new(
        run_id: ctx.run.id,
        actor: reviewer,
        worktree: ctx.worktree,
        metadata: %{script: ctx.script}
      )

    assert {:error, {:forbidden, {:effect_class, :write}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/app.ex"},
               reviewer_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert Script.calls(ctx.script) == []
    assert MemoryJournal.records(ctx.journal_server) == []
  end

  test "dispatch refuses a hand-built context carrying privileged forge credentials", ctx do
    Code.ensure_loaded!(Tools)
    refute {:start_guard, 8} in Tools.__info__(:functions)
    :ok = Script.enqueue(ctx.script, {:ok, "must not run"})

    forged_ctx = %{ctx.context | credentials: %{forge_write: "forged-write-secret"}}

    assert {:error, {:forbidden, :privileged_credentials_forbidden}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/app.ex"},
               forged_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert Script.calls(ctx.script) == []
    assert MemoryJournal.records(ctx.journal_server) == []
  end

  test "secret in tool input or output never reaches the journal unredacted", ctx do
    leaked_output =
      "leaked super-secret-model-token-xyz and ghp_abcdefghijklmnopqrstuvwxyz123456"

    :ok = Script.enqueue(ctx.script, {:ok, leaked_output})

    input = %{
      "path" => "lib/app.ex",
      "note" => "using super-secret-forge-read-xyz and sk-ant-abcdefghijklmnopqrstuvwxyz1234"
    }

    assert {:ok, %Result{output: %Untrusted{content: returned_text}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               input,
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    refute String.contains?(returned_text, "super-secret-model-token-xyz")
    refute String.contains?(returned_text, "ghp_abcdefghijklmnopqrstuvwxyz123456")

    all_journal_text = inspect(MemoryJournal.records(ctx.journal_server))
    refute String.contains?(all_journal_text, "super-secret-model-token-xyz")
    refute String.contains?(all_journal_text, "super-secret-forge-read-xyz")
    refute String.contains?(all_journal_text, "ghp_abcdefghijklmnopqrstuvwxyz123456")
    refute String.contains?(all_journal_text, "sk-ant-abcdefghijklmnopqrstuvwxyz1234")
    assert String.contains?(all_journal_text, "[REDACTED]")
  end

  test "raised exception with credential leaks nothing to logs, telemetry, or caller", ctx do
    events = attach_dispatch_telemetry()
    :ok = Script.enqueue(ctx.script, {:raise, "boom super-secret-model-token-xyz"})

    log =
      capture_log(fn ->
        assert {:error, {:interrupted, :raised, intent_id}} =
                 Tools.dispatch(
                   ctx.bound_journal,
                   "demo.write",
                   %{"path" => "lib/app.ex"},
                   ctx.context,
                   registry: ctx.registry,
                   task_supervisor: ctx.task_sup
                 )

        assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
                 Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
      end)

    refute String.contains?(log, "super-secret-model-token-xyz")

    assert_receive {:telemetry_event, ^events, metadata}
    assert metadata.reason == :interrupted
    refute String.contains?(inspect(metadata), "super-secret-model-token-xyz")
  end

  test "crashed tool leaves intent unresolved and reconciles to unknown/ambiguous (W1)", ctx do
    :ok = Script.enqueue(ctx.script, {:crash, :boom})

    assert {:error, {:interrupted, :exited, intent_id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
             Journal.list_unresolved(ctx.journal, 1, 10, 5_000)

    assert {:ok, _seq} = Journal.reconcile(ctx.journal, nil, 5_000)
    assert {:ok, []} = Journal.list_unresolved(ctx.journal, 1, 10, 5_000)

    assert {:ok, [{_seq, %OperatorHold{intent: held_intent, outcome: outcome}}]} =
             Journal.list_operator_holds(ctx.journal, 1, 10, 5_000)

    assert held_intent.id == intent_id
    assert outcome.status == :ambiguous
  end

  test "malformed tool return and unknown_effect stay unresolved", ctx do
    :ok = Script.enqueue(ctx.script, fn _in, _c, _d -> :malformed_return end)

    assert {:error, {:interrupted, :invalid_tool_return, id1}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/a.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    :ok = Script.enqueue(ctx.script, {:error, {:unknown_effect, :ack_lost}})

    assert {:error, {:unknown_effect, id2}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/b.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert {:ok, unresolved} = Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
    assert Enum.map(unresolved, fn {_seq, intent} -> intent.id end) == [id1, id2]
  end

  test "timed-out tool worker exits before reconciliation, even when trapping exits", ctx do
    test_pid = self()
    clock_server = start_supervised!(Clock.Test)
    clock = Clock.Test.clock(clock_server)
    timed_ctx = %{ctx.context | clock: clock}

    :ok =
      Script.enqueue(ctx.script, fn _input, context, _deadline ->
        Process.flag(:trap_exit, true)
        send(test_pid, {:worker_pid, self()})
        Clock.sleep(context.clock, 10_000)
        {:ok, "too late"}
      end)

    caller =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.write",
          %{"path" => "lib/slow.ex"},
          timed_ctx,
          registry: ctx.registry,
          task_supervisor: ctx.task_sup,
          timeout_ms: 1_000
        )
      end)

    assert_receive {:worker_pid, worker_pid}, 1_000
    worker_ref = Process.monitor(worker_pid)

    assert :ok = Clock.Test.await_pending(clock, 2, 1_000)
    assert :ok = Clock.Test.advance(clock, 1_000)

    assert {:error, {:interrupted, :timeout, intent_id}} = Task.await(caller, 5_000)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, :killed}, 1_000

    assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
             Journal.list_unresolved(ctx.journal, 1, 10, 5_000)

    assert {:ok, _seq} = Journal.reconcile(ctx.journal, nil, 5_000)

    assert {:ok, [{_seq, %OperatorHold{intent: %EffectIntent{id: ^intent_id}}}]} =
             Journal.list_operator_holds(ctx.journal, 1, 10, 5_000)
  end

  test "handshake does not acknowledge or run callback after deadline expires", ctx do
    clock_server = start_supervised!(Clock.Test, id: :handshake_clock)
    clock = Clock.Test.clock(clock_server)
    timed_ctx = %{ctx.context | clock: clock}
    caller_sup = start_supervised!({Task.Supervisor, max_children: 1}, id: :handshake_caller_sup)

    :ok = Script.enqueue(ctx.script, {:ok, "must not run after deadline"})

    caller_task =
      Task.Supervisor.async_nolink(caller_sup, fn ->
        receive do
          :go ->
            Tools.dispatch(
              ctx.bound_journal,
              "demo.write",
              %{"path" => "lib/stale_handshake.ex"},
              timed_ctx,
              registry: ctx.registry,
              task_supervisor: ctx.task_sup,
              timeout_ms: 1_000
            )
        after
          5_000 -> {:error, :setup_timeout}
        end
      end)

    caller = caller_task.pid

    ref =
      Fault.inject(
        [:ab, :tools, :before_worker_ack],
        {:apply,
         fn _meta ->
           :ok = Clock.Test.advance(clock, 1_000)
           :ok
         end},
        scope: {:pids, [caller]}
      )

    on_exit(fn -> Fault.clear(ref) end)

    :erlang.trace(caller, true, [:send])
    send(caller, :go)

    assert {:error, {:interrupted, :timeout, intent_id}} = Task.await(caller_task, 5_000)

    sent = drain_traced_sends(caller, [])
    assert Enum.any?(sent, &match?({:go, _}, &1))
    refute Enum.any?(sent, &match?({:worker_ack, _}, &1))
    assert Script.calls(ctx.script) == []

    assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
             Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
  end

  test "killing the dispatch caller stops the running tool worker", ctx do
    test_pid = self()
    clock_server = start_supervised!(Clock.Test, id: :caller_loss_clock)
    clock = Clock.Test.clock(clock_server)
    timed_ctx = %{ctx.context | clock: clock}

    :ok =
      Script.enqueue(ctx.script, fn _input, context, _deadline ->
        send(test_pid, {:worker_pid, self()})
        Clock.sleep(context.clock, 10_000)
        {:ok, "should never finish"}
      end)

    caller_pid =
      spawn(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.write",
          %{"path" => "lib/abandoned.ex"},
          timed_ctx,
          registry: ctx.registry,
          task_supervisor: ctx.task_sup,
          timeout_ms: 10_000
        )
      end)

    assert_receive {:worker_pid, worker_pid}, 1_000
    worker_ref = Process.monitor(worker_pid)

    Process.exit(caller_pid, :kill)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, _reason}, 1_000
  end

  test "timeout and supervisor loss do not hang or crash the dispatch caller", ctx do
    # Timeout completes even while the task supervisor is suspended.
    sup_a = start_supervised!({Task.Supervisor, max_children: 4}, id: :suspend_sup)
    clock_server = start_supervised!(Clock.Test, id: :suspend_clock)
    clock = Clock.Test.clock(clock_server)
    timed_ctx = %{ctx.context | clock: clock}
    test_pid = self()

    :ok =
      Script.enqueue(ctx.script, fn _input, context, _deadline ->
        send(test_pid, {:worker_pid, self()})
        Clock.sleep(context.clock, 10_000)
        {:ok, "late"}
      end)

    caller =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.write",
          %{"path" => "lib/sup_stall.ex"},
          timed_ctx,
          registry: ctx.registry,
          task_supervisor: sup_a,
          timeout_ms: 1_000
        )
      end)

    assert_receive {:worker_pid, worker_pid}, 1_000
    worker_ref = Process.monitor(worker_pid)
    assert :ok = Clock.Test.await_pending(clock, 2, 1_000)

    :ok = :sys.suspend(sup_a)

    on_exit(fn ->
      if Process.alive?(sup_a), do: :sys.resume(sup_a)
    end)

    assert :ok = Clock.Test.advance(clock, 1_000)
    assert {:error, {:interrupted, :timeout, _intent_id}} = Task.await(caller, 5_000)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, _reason}, 1_000
    :ok = :sys.resume(sup_a)

    # Supervisor death mid-run returns {:error, {:interrupted, :killed, intent_id}}.
    {:ok, sup_b} = Task.Supervisor.start_link(max_children: 4)
    Process.unlink(sup_b)

    :ok =
      Script.enqueue(ctx.script, fn _input, context, _deadline ->
        send(test_pid, {:worker_b, self()})
        Clock.sleep(context.clock, 10_000)
        {:ok, "late"}
      end)

    caller_b =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.write",
          %{"path" => "lib/sup_die.ex"},
          timed_ctx,
          registry: ctx.registry,
          task_supervisor: sup_b,
          timeout_ms: 10_000
        )
      end)

    assert_receive {:worker_b, worker_b}, 1_000
    ref_b = Process.monitor(worker_b)
    Process.exit(sup_b, :kill)

    assert {:error, {:interrupted, :killed, _intent_id}} = Task.await(caller_b, 5_000)
    assert_receive {:DOWN, ^ref_b, :process, ^worker_b, _reason}, 1_000
  end

  test "tool exceeding max_heap_size is killed and leaves intent unresolved (W8/W9)", ctx do
    :ok = Script.enqueue(ctx.script, :exhaust_heap)

    assert {:error, {:interrupted, :killed, intent_id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/huge.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               max_heap_words: 100_000
             )

    assert {:ok, [{_seq, %EffectIntent{id: ^intent_id}}]} =
             Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
  end

  test "output size budget checks complete worker message at the guard boundary", ctx do
    # Budgets below min_output_bytes/0 (fixed control-message allowance) are rejected.
    assert {:error, {:invalid_dispatch, :max_output_bytes}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/too_small.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               max_output_bytes: Tools.min_output_bytes() - 1
             )

    # A 220-byte body fits inside 500 bytes when wrapped alone, but exceeds 500 bytes
    # once the journal copy is included in the complete worker message.
    body = String.duplicate("z", 220)
    assert :erlang.external_size(Untrusted.wrap(body, "demo.read")) < 500
    :ok = Script.enqueue(ctx.script, {:ok, body})

    assert {:error, {:output_too_large, full_msg_size, full_id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/full_msg.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               max_output_bytes: 500
             )

    assert full_msg_size > 500
    [_intent_rec, outcome_rec] = MemoryJournal.records(ctx.journal_server)
    assert %EffectOutcome{intent_id: ^full_id, status: :succeeded} = outcome_rec.payload
    assert outcome_rec.payload.details["output_truncated"] == true
    assert outcome_rec.payload.details["trust"] == "untrusted"

    # 200-byte raw string expands to ~2,000 bytes after redacting 1-byte credential "a".
    {:ok, expand_ctx} =
      Context.new(
        run_id: ctx.run.id,
        actor: ctx.context.actor,
        worktree: ctx.worktree,
        credentials: %{model_api: "a"},
        metadata: %{script: ctx.script}
      )

    :ok = Script.enqueue(ctx.script, {:ok, String.duplicate("a", 200)})

    assert {:error, {:output_too_large, expanded_size, _intent_id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/expand.ex"},
               expand_ctx,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup,
               max_output_bytes: 512
             )

    assert expanded_size > 512

    # Trace :receive on the guard itself for both oversized success and confirmed error
    # to prove every message sent by the worker stays within max_output_bytes.
    test_pid = self()

    :ok =
      Script.enqueue(ctx.script, fn _in, _c, _d ->
        {:links, [guard_pid]} = Process.info(self(), :links)
        send(test_pid, {:guard_ready, guard_pid, self()})

        receive do
          :proceed -> {:ok, String.duplicate("x", 20_000)}
        end
      end)

    ok_task =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.read",
          %{"path" => "lib/giant.ex"},
          ctx.context,
          registry: ctx.registry,
          task_supervisor: ctx.task_sup,
          max_output_bytes: 512
        )
      end)

    assert_receive {:guard_ready, guard_ok, worker_ok}, 1_000
    :erlang.trace(guard_ok, true, [:receive])
    send(worker_ok, :proceed)

    assert {:error, {:output_too_large, giant_size, _id}} = Task.await(ok_task, 5_000)
    assert giant_size > 20_000

    traced_ok = drain_traced_receives(guard_ok, [])
    assert traced_ok != []
    assert Enum.all?(traced_ok, fn msg -> :erlang.external_size(msg) <= 512 end)

    min_bytes = Tools.min_output_bytes()

    :ok =
      Script.enqueue(ctx.script, fn _in, _c, _d ->
        {:links, [guard_pid]} = Process.info(self(), :links)
        send(test_pid, {:guard_err_ready, guard_pid, self()})

        receive do
          :proceed -> {:error, String.duplicate("e", 20_000)}
        end
      end)

    err_task =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.read",
          %{"path" => "lib/giant_err.ex"},
          ctx.context,
          registry: ctx.registry,
          task_supervisor: ctx.task_sup,
          max_output_bytes: min_bytes
        )
      end)

    assert_receive {:guard_err_ready, guard_err, worker_err}, 1_000
    :erlang.trace(guard_err, true, [:receive])
    send(worker_err, :proceed)

    assert {:error, {:tool_failed, %Untrusted{content: :error_output_too_large}, _id}} =
             Task.await(err_task, 5_000)

    traced_err = drain_traced_receives(guard_err, [])
    assert traced_err != []
    assert Enum.all?(traced_err, fn msg -> :erlang.external_size(msg) <= min_bytes end)
  end

  test "late admission guard frees its supervisor slot at the request deadline", ctx do
    sup = start_supervised!({Task.Supervisor, max_children: 1}, id: :late_adm_sup)
    clock_server = start_supervised!(Clock.Test, id: :late_adm_clock)
    clock = Clock.Test.clock(clock_server)
    timed_ctx = %{ctx.context | clock: clock}

    :ok = :sys.suspend(sup)

    on_exit(fn ->
      if Process.alive?(sup), do: :sys.resume(sup)
    end)

    # Admission call times out while supervisor is suspended (uses real 50 ms call timeout).
    assert {:error, :timeout} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/late.ex"},
               timed_ctx,
               registry: ctx.registry,
               task_supervisor: sup,
               timeout_ms: 50
             )

    # Resuming the supervisor processes the queued start late; advancing the clock
    # past the request deadline causes the guard to exit and free the slot.
    :ok = :sys.resume(sup)
    assert :ok = Clock.Test.await_pending(clock, 1, 1_000)

    [{_, guard_pid, _, _}] = DynamicSupervisor.which_children(sup)
    guard_ref = Process.monitor(guard_pid)

    assert :ok = Clock.Test.advance(clock, 50)
    assert_receive {:DOWN, ^guard_ref, :process, ^guard_pid, :normal}, 1_000
    assert :ok = await_supervisor_empty(sup, 100)

    :ok = Script.enqueue(ctx.script, {:ok, "recovered"})

    assert {:ok, %Result{}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/after_late.ex"},
               timed_ctx,
               registry: ctx.registry,
               task_supervisor: sup,
               timeout_ms: 1_000
             )
  end

  test "accepts {:via, Registry, ...} task_supervisor references", ctx do
    via_reg = :"ab_tools_via_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Elixir.Registry, keys: :unique, name: via_reg})
    via_name = {:via, Elixir.Registry, {via_reg, :tool_sup}}
    start_supervised!({Task.Supervisor, name: via_name, max_children: 4}, id: :via_sup)

    :ok = Script.enqueue(ctx.script, {:ok, "via ok"})

    assert {:ok, %Result{output: %Untrusted{content: "via ok"}}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/via.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: via_name
             )
  end

  test "explicitly rejects {:global, _} and {name, node} task_supervisor references", ctx do
    assert {:error, {:invalid_dispatch, :remote_supervisor}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/remote1.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: {:global, :remote_sup}
             )

    assert {:error, {:invalid_dispatch, :remote_supervisor}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/remote2.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: {:remote_sup, :other@node}
             )
  end

  test "confirmed tool error preserves untrusted envelope and trust metadata", ctx do
    :ok = Script.enqueue(ctx.script, {:error, "failed with super-secret-model-token-xyz"})

    assert {:error, {:tool_failed, %Untrusted{source: "demo.read", content: reason}, intent_id}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.read",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    refute String.contains?(reason, "super-secret-model-token-xyz")
    assert {:ok, []} = Journal.list_unresolved(ctx.journal, 1, 10, 5_000)

    [_intent_rec, outcome_rec] = MemoryJournal.records(ctx.journal_server)
    assert %EffectOutcome{intent_id: ^intent_id, status: :failed} = outcome_rec.payload
    assert outcome_rec.payload.details["trust"] == "untrusted"
    refute String.contains?(inspect(outcome_rec), "super-secret-model-token-xyz")
  end

  test "journal failure before intent stops tool execution (W5)", ctx do
    :ok = Script.enqueue(ctx.script, {:ok, "must not run"})
    ref = Fault.error_at([:ab, :tools, :before_intent], :enospc)
    on_exit(fn -> Fault.clear(ref) end)

    assert {:error, {:journal_error, :enospc}} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/app.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: ctx.task_sup
             )

    assert Script.calls(ctx.script) == []
    assert MemoryJournal.records(ctx.journal_server) == []
  end

  test "overloaded task supervisor rejects call without leaving unresolved intent (W8)", ctx do
    tight_sup = start_supervised!({Task.Supervisor, max_children: 1}, id: :tight_sup)
    parent = self()

    :ok =
      Script.enqueue(ctx.script, fn _input, _context, _deadline ->
        send(parent, {:slot_held, self()})

        receive do
          :release_slot -> {:ok, "first done"}
        after
          30_000 -> {:error, :test_timeout}
        end
      end)

    :ok = Script.enqueue(ctx.script, {:ok, "should not start"})

    first =
      Task.async(fn ->
        Tools.dispatch(
          ctx.bound_journal,
          "demo.write",
          %{"path" => "lib/first.ex"},
          ctx.context,
          registry: ctx.registry,
          task_supervisor: tight_sup,
          timeout_ms: 30_000
        )
      end)

    assert_receive {:slot_held, worker_pid}, 30_000
    worker_mon = Process.monitor(worker_pid)

    assert {:error, :overloaded} =
             Tools.dispatch(
               ctx.bound_journal,
               "demo.write",
               %{"path" => "lib/second.ex"},
               ctx.context,
               registry: ctx.registry,
               task_supervisor: tight_sup,
               timeout_ms: 30_000
             )

    send(worker_pid, :release_slot)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :normal}, 30_000
    assert {:ok, %Result{}} = Task.await(first, 30_000)
    assert {:ok, []} = Journal.list_unresolved(ctx.journal, 1, 10, 5_000)
    assert length(Script.calls(ctx.script)) == 1
  end

  defp attach_dispatch_telemetry do
    handler_id = "dispatch-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:ab, :tools, :dispatch],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:telemetry_event, handler_id, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    handler_id
  end

  defp drain_traced_receives(pid, acc) do
    receive do
      {:trace, ^pid, :receive, msg} -> drain_traced_receives(pid, [msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp drain_traced_sends(pid, acc) do
    receive do
      {:trace, ^pid, tag, msg, _to} when tag in [:send, :send_to_non_existing_process] ->
        drain_traced_sends(pid, [msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp await_supervisor_empty(sup, attempts) when attempts > 0 do
    if DynamicSupervisor.count_children(sup).active == 0 do
      :ok
    else
      :erlang.yield()
      await_supervisor_empty(sup, attempts - 1)
    end
  end

  defp await_supervisor_empty(_sup, 0), do: {:error, :not_empty}
end
