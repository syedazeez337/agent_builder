defmodule AB.Factory.P0CorrectnessTest do
  use ExUnit.Case, async: true

  alias AB.Agent.Options
  alias AB.Factory.Proof

  test "Proof.all_passed?/1 returns false for empty evidence and true only when exec entries pass" do
    empty = Proof.new("issue-1", "abc123")
    refute Proof.all_passed?(empty)

    note_only = Proof.note(empty, "no checks executed")
    refute Proof.all_passed?(note_only)

    passed = %{
      empty
      | entries: [%{kind: :exec, command: ["true"], exit_status: 0, output: "", duration_ms: 1}]
    }

    assert Proof.all_passed?(passed)

    failed = %{
      passed
      | entries:
          passed.entries ++
            [%{kind: :exec, command: ["false"], exit_status: 1, output: "fail", duration_ms: 1}]
    }

    refute Proof.all_passed?(failed)
  end

  test "explicit OpenRouter/OpenAI-compatible worker profile with provider_options is accepted by Options.prepare/1" do
    worker_profile = [
      provider: :openai_compatible,
      model: "deepseek/deepseek-v4.1-flash-1017",
      provider_options: [endpoint: "https://openrouter.ai/api/v1/chat/completions"]
    ]

    assert {:ok, _session} = Options.prepare(worker_profile)
  end
end
