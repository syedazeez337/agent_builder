defmodule AB.Agent.DiagnosticsTest do
  use ExUnit.Case, async: false

  alias AB.Agent.{ATIF, Cascade, Diagnostics, Options}

  test "preflight passes all runtime and execution probes on current OS" do
    assert {:ok, report} = Diagnostics.preflight(cwd: File.cwd!())
    assert report["ok"] == true
    assert report["failed_probes"] == []
    assert report["probes"]["runtime"]["status"] == "ok"
    assert report["probes"]["crypto"]["status"] == "ok"
    assert report["probes"]["elish_tier1"]["status"] == "ok"
    assert report["probes"]["external_exec"]["status"] == "ok"
    assert report["probes"]["shell_pipeline"]["status"] == "ok"
    assert report["probes"]["nonzero_exit"]["status"] == "ok"
    assert report["probes"]["nonzero_exit"]["exit_code"] == 7
  end

  test "infra circuit breaker trips after 3 consecutive infra failures with different arguments" do
    recent =
      []
      |> Cascade.record_tool_call(
        "bash",
        %{"command" => "git status"},
        false,
        "guardian_unavailable"
      )
      |> Cascade.record_tool_call(
        "bash",
        %{"command" => "python --version"},
        false,
        "guardian_unavailable"
      )

    assert :ok = Cascade.infra_circuit_state(recent)

    recent =
      Cascade.record_tool_call(
        recent,
        "bash",
        %{"command" => "which git"},
        false,
        "guardian_unavailable"
      )

    assert {:tripped, "guardian_unavailable", 3} = Cascade.infra_circuit_state(recent)
    nudge = Cascade.infra_nudge(recent)
    assert is_binary(nudge)
    assert nudge =~ "infra_circuit"
    assert nudge =~ "guardian_unavailable"
  end

  test "infra circuit breaker does not trip on ordinary non-infra errors" do
    recent =
      []
      |> Cascade.record_tool_call("bash", %{"command" => "cmd1"}, false, "command_failed")
      |> Cascade.record_tool_call("bash", %{"command" => "cmd2"}, false, "command_failed")
      |> Cascade.record_tool_call("bash", %{"command" => "cmd3"}, false, "command_failed")

    assert :ok = Cascade.infra_circuit_state(recent)
    assert nil == Cascade.infra_nudge(recent)
  end

  test "ATIF preserves tool diagnostics and recursively redacts lists and maps" do
    tmp = Path.join(System.tmp_dir!(), "ab_atif_diag_#{System.unique_integer([:positive])}.jsonl")
    on_exit(fn -> File.rm(tmp) end)

    System.put_env("OPENROUTER_API_KEY", "sk-or-secret-test-token-99999")
    on_exit(fn -> System.delete_env("OPENROUTER_API_KEY") end)

    sink = ATIF.event_sink(tmp, "diag-session")

    sink.(
      {:tool_done,
       %{
         id: "call-1",
         tool: "bash",
         status: "error",
         duration_ms: 2,
         exit_code: nil,
         error_class: "guardian_unavailable",
         arguments: %{
           "command" => "echo sk-or-secret-test-token-99999",
           "tags" => ["sk-or-secret-test-token-99999"]
         },
         output_preview: "failed with sk-or-secret-test-token-99999"
       }}
    )

    [line] = tmp |> File.read!() |> String.split("\n", trim: true)
    decoded = JSON.decode!(line)
    assert decoded["error_class"] == "guardian_unavailable"
    assert decoded["duration_ms"] == 2
    refute line =~ "sk-or-secret-test-token-99999"
  end

  test "Options accepts uncapped budgets and 1 MiB context window" do
    tmp_wt = Path.join(System.tmp_dir!(), "ab_opt_wt_#{System.unique_integer([:positive])}")
    tmp_root = Path.join(System.tmp_dir!(), "ab_opt_root_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_wt)
    File.mkdir_p!(tmp_root)

    on_exit(fn ->
      File.rm_rf!(tmp_wt)
      File.rm_rf!(tmp_root)
    end)

    opts = [
      worktree: tmp_wt,
      root: tmp_root,
      task: "test uncapped budgets",
      provider: :mock,
      max_turns: :infinity,
      max_tokens: :infinity,
      context_tokens: 1_048_576,
      auto_compact: true,
      verify_completion: true
    ]

    assert {:ok, session} = Options.prepare(opts)
    assert {:ok, prepared} = Options.with_initial(session, opts, tmp_root)
    assert prepared.initial["limits"]["max_turns"] == nil
    assert prepared.initial["limits"]["max_tokens"] == nil
    assert prepared.initial["limits"]["context_tokens"] == 1_048_576
    assert prepared.initial["auto_compact"] == true
    assert prepared.initial["completion"]["enabled"] == true

    # Exercise a full mock run with uncapped budgets to prove Engine never does nil arithmetic.
    assert {:ok, id, _pid} = AB.Agent.start(Keyword.put(opts, :notify, self()))
    assert_receive {:ab_agent_result, ^id, %AB.Agent.Result{status: :completed}}, 5_000
  end
end
