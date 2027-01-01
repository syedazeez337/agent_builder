defmodule AB.Agent.CriticTest do
  use ExUnit.Case, async: true

  alias AB.Agent.{ATIF, Critic}
  alias AB.Observe.Clock
  alias AB.Provider.Result

  defmodule ApprovedAdapter do
    def turn(_request, _opts) do
      {:ok,
       %Result{
         content: [
           ~s({"done": true, "feedback": "", "checklist": [{"requirement": "core", "met": true, "evidence": "probe exited 0"}]})
         ],
         stop_reason: :end_turn
       }}
    end
  end

  defmodule RejectedAdapter do
    def turn(_request, _opts) do
      {:ok,
       %Result{
         content: [
           """
           ```json
           {"done": false, "feedback": "HTTP GET / returned 404 instead of 200", "checklist": [{"requirement": "HTTP 200", "met": false, "evidence": "curl returned 404"}]}
           ```
           """
         ],
         stop_reason: :end_turn
       }}
    end
  end

  defmodule CrashingAdapter do
    def turn(_request, _opts), do: raise("simulated critic adapter crash")
  end

  test "parse_verdict handles raw JSON, fenced JSON, and rejects malformed output" do
    assert {:ok, %{"done" => true}} = Critic.parse_verdict(~s({"done": true, "feedback": ""}))

    assert {:ok, %{"done" => false, "feedback" => "missing file"}} =
             Critic.parse_verdict(
               "Result:\n```json\n{\"done\": false, \"feedback\": \"missing file\"}\n```"
             )

    assert {:error, :invalid_verdict} = Critic.parse_verdict("not json at all")
    assert {:error, :invalid_verdict} = Critic.parse_verdict(~s({"done": "yes"}))
  end

  test "format_objection formats feedback and unmet checklist items cleanly" do
    msg =
      Critic.format_objection(%{
        "done" => false,
        "feedback" => "Output CSV header is missing.",
        "checklist" => [
          %{"requirement" => "CSV header", "met" => false, "evidence" => "head -n 1 had data"},
          %{"requirement" => "row count", "met" => true, "evidence" => "10 rows"}
        ]
      })

    assert msg =~ "NOT yet complete"
    assert msg =~ "Output CSV header is missing."
    assert msg =~ "CSV header: head -n 1 had data"
    refute msg =~ "row count"
  end

  @tag :tmp_dir
  test "review returns :approved, {:rejected, objection}, and fails open on crash", %{
    tmp_dir: dir
  } do
    clock = Clock.system()
    deadline = Clock.monotonic_time(clock) + 120_000

    snapshot = %{
      "worktree" => dir,
      "provider" => "mock",
      "model" => "mock-model",
      "independent_review" => true,
      "critic_rounds" => 0,
      "critic_max_rounds" => 1,
      "critic_mode" => "task_first_changes",
      "base" => [["user", "Build a hello world CLI"]],
      "groups" => [],
      "completion" => %{"revision" => 2, "modified_files" => %{"hello.py" => 1}}
    }

    assert Critic.should_review?(snapshot, 120_000)

    {:ok, run_id} = AB.Data.ID.new("run")

    runtime_ok = %{
      clock: clock,
      adapter: ApprovedAdapter,
      provider_options: [],
      target_timeouts: %{}
    }

    assert {:ok, :approved, %{done: true}} =
             Critic.review(snapshot, runtime_ok, deadline, run_id)

    runtime_rej = %{
      clock: clock,
      adapter: RejectedAdapter,
      provider_options: [],
      target_timeouts: %{}
    }

    assert {:ok, {:rejected, objection}, %{done: false}} =
             Critic.review(snapshot, runtime_rej, deadline, run_id)

    assert objection =~ "HTTP GET / returned 404"

    runtime_crash = %{
      clock: clock,
      adapter: CrashingAdapter,
      provider_options: [],
      target_timeouts: %{}
    }

    assert {:ok, :inconclusive, %{done: nil, error: {:critic_crashed, _}}} =
             Critic.review(snapshot, runtime_crash, deadline, run_id)
  end

  @tag :tmp_dir
  test "ATIF event sink records reasoning_effort, completion_gate, context_pruned, and critic_review",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "traj.jsonl")
    sink = ATIF.event_sink(path, "sess-1")

    sink.(
      {:model_started,
       %{turn: 1, kind: :turn, reasoning_effort: "high", effort_trigger: "adaptive"}}
    )

    sink.(
      {:turn_usage,
       %{
         turn: 1,
         stop_reason: :end_turn,
         input_tokens: 100,
         output_tokens: 50,
         cache_read_tokens: 80,
         cache_write_tokens: 0,
         cost_nano_usd: 1_000,
         reasoning_effort: "high",
         effort_trigger: "adaptive"
       }}
    )

    sink.(
      {:completion_gate,
       %{decision: :rejected, reason: :unverified_mutation, attempt: 1, mode: :user_recheck_early}}
    )

    sink.({:context_pruned, %{reclaimed_tokens: 25_000}})

    sink.(
      {:critic_review,
       %{
         done: false,
         round: 1,
         duration_ms: 420,
         critic_model: "m",
         critic_mode: "task_first_changes",
         feedback_bytes: 120
       }}
    )

    records =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert Enum.map(records, & &1["type"]) == [
             "turn_start",
             "model_turn",
             "completion_gate",
             "context_pruned",
             "critic_review"
           ]

    model_turn = Enum.at(records, 1)
    assert model_turn["reasoning_effort"] == "high"
    assert model_turn["effort_trigger"] == "adaptive"

    gate = Enum.at(records, 2)
    assert gate["decision"] == "rejected"
    assert gate["mode"] == "user_recheck_early"
  end

  test "parse_verdict prefers the final fenced JSON block and ignores earlier braces in prose" do
    text = """
    I checked the probe output `{status: ok}` and ran:
    ```json
    {"sample": "not a verdict"}
    ```
    Final verdict:
    ```json
    {"done": false, "feedback": "ars(dnorm, 100) failed", "checklist": [{"requirement": "positional args", "met": false, "evidence": "lower error"}]}
    ```
    """

    assert {:ok, %{"done" => false, "feedback" => "ars(dnorm, 100) failed"}} =
             Critic.parse_verdict(text)
  end

  @tag :tmp_dir
  test "critic accepts typed submit_verdict tool calls directly", %{tmp_dir: root} do
    defmodule VerdictToolAdapter do
      import ExUnit.Assertions
      alias AB.Provider.Result

      def turn(request, _opts) do
        assert Enum.any?(request.tools, &(&1["name"] == "submit_verdict"))
        assert request.max_tokens >= 16_384
        assert request.reasoning_effort == :high

        {:ok,
         %Result{
           stop_reason: :tool_use,
           content: [
             {:tool_use, "call_v1", "submit_verdict",
              %{
                "done" => false,
                "feedback" => "clean HTML was mutated",
                "checklist" => [
                  %{
                    "requirement" => "preserve clean HTML",
                    "met" => false,
                    "evidence" => "<br> became <br/>"
                  }
                ]
              }}
           ]
         }}
      end
    end

    snapshot = %{
      "worktree" => root,
      "model" => "test-model",
      "provider" => "mock",
      "base" => [["user", "Build filter.py preserving clean HTML"]],
      "completion" => %{"revision" => 2, "modified_files" => %{"filter.py" => 1}},
      "independent_review" => true,
      "critic_rounds" => 0
    }

    runtime = %{
      clock: AB.Observe.Clock.system(),
      adapter: VerdictToolAdapter,
      provider_options: []
    }

    deadline = System.monotonic_time(:millisecond) + 120_000
    {:ok, run_id} = AB.Data.ID.new("run")

    assert {:ok, {:rejected, objection}, %{done: false, turns: 1}} =
             Critic.review(snapshot, runtime, deadline, run_id)

    assert objection =~ "clean HTML was mutated"
    assert objection =~ "<br> became <br/>"
  end

  @tag :tmp_dir
  test "critic nudges once on empty/prose turn before succeeding on turn 2", %{tmp_dir: root} do
    counter = start_supervised!({Agent, fn -> 0 end})

    defmodule NudgeThenVerdictAdapter do
      alias AB.Provider.Result

      def turn(_request, opts) do
        counter = Keyword.fetch!(opts, :counter)
        n = Agent.get_and_update(counter, fn c -> {c + 1, c + 1} end)

        if n == 1 do
          {:ok, %Result{stop_reason: :max_tokens, content: []}}
        else
          {:ok,
           %Result{
             stop_reason: :tool_use,
             content: [
               {:tool_use, "call_v2", "submit_verdict",
                %{"done" => true, "feedback" => "all probes passed", "checklist" => []}}
             ]
           }}
        end
      end
    end

    snapshot = %{
      "worktree" => root,
      "model" => "test-model",
      "provider" => "mock",
      "base" => [["user", "Build tool"]],
      "completion" => %{"revision" => 2, "modified_files" => %{}},
      "independent_review" => true,
      "critic_rounds" => 0
    }

    runtime = %{
      clock: AB.Observe.Clock.system(),
      adapter: NudgeThenVerdictAdapter,
      provider_options: [counter: counter]
    }

    deadline = System.monotonic_time(:millisecond) + 120_000
    {:ok, run_id} = AB.Data.ID.new("run")

    assert {:ok, :approved, %{done: true, turns: 2}} =
             Critic.review(snapshot, runtime, deadline, run_id)
  end
end
