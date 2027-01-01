defmodule AB.Agent.V10ReasoningAndGroundingTest do
  use ExUnit.Case, async: true

  alias AB.Agent.{Cascade, Completion, RepoGrounding}

  @moduletag :tmp_dir

  test "supports fixed:<level> control arms for strict apples-to-apples bakeoffs" do
    for {spec, expected} <- [
          {"fixed:none", :none},
          {"fixed:minimal", :minimal},
          {"fixed:low", :low},
          {"fixed:medium", :medium},
          {"fixed:high", :high}
        ] do
      snapshot = %{
        "reasoning_effort" => spec,
        "turns" => 5,
        "recent_tools" => [%{"tool" => "bash", "hash" => "abc", "ok" => false}]
      }

      assert {^expected, :fixed} = Cascade.route(snapshot, :turn)
    end
  end

  test "adaptive multi-tier routing floors routine turns at :medium and escalates to :high" do
    base = %{
      "reasoning_effort" => "adaptive",
      "mode" => "native",
      "turns" => 0,
      "base" => [["user", "Fix a typo"]],
      "recent_tools" => [],
      "completion" => Completion.initial(true)
    }

    # Concise Turn 0 -> :medium
    assert {:medium, :initial_diagnosis} = Cascade.route(base, :turn)

    # Complex Turn 0 -> :high
    complex = Map.put(base, "base", [["user", String.duplicate("x", 450)]])
    assert {:high, :initial_architecture} = Cascade.route(complex, :turn)

    # Routine read/search turn -> :medium
    read_turn = %{
      base
      | "turns" => 2,
        "recent_tools" => [%{"tool" => "read_file", "hash" => "1", "ok" => true}]
    }

    assert {:medium, :routine_inspection} = Cascade.route(read_turn, :turn)

    # Implementation edit turn -> :high
    edit_turn = %{
      base
      | "turns" => 3,
        "recent_tools" => [%{"tool" => "edit_file", "hash" => "2", "ok" => true}]
    }

    assert {:high, :implementation_turn} = Cascade.route(edit_turn, :turn)

    # Stall/timeout recovery -> :high (never downgrade on errors/stalls)
    stall_turn = %{
      base
      | "turns" => 4,
        "recent_tools" => [
          %{"tool" => "bash", "hash" => "3", "ok" => false, "error_class" => "command_stalled"}
        ]
    }

    assert {:high, :stall_or_timeout_recovery} = Cascade.route(stall_turn, :turn)

    # Multi-failure recovery -> :high
    multi_err_turn = %{
      base
      | "turns" => 4,
        "recent_tools" => [
          %{"tool" => "bash", "hash" => "a", "ok" => false},
          %{"tool" => "bash", "hash" => "b", "ok" => false}
        ]
    }

    assert {:high, :error_recovery} = Cascade.route(multi_err_turn, :turn)

    # Complex task bash execution -> :high
    complex_bash = %{
      complex
      | "turns" => 4,
        "recent_tools" => [%{"tool" => "bash", "hash" => "ok", "ok" => true}]
    }

    assert {:high, :complex_exec_turn} = Cascade.route(complex_bash, :turn)

    # Pre-completion audit turn -> :high
    audit_turn = %{base | "turns" => 5, "completion" => %{"nudges" => 1}}
    assert {:high, :completion_audit} = Cascade.route(audit_turn, :turn)

    # Persistent doom loop with 3+ failures -> :high
    doom_turn = %{
      base
      | "turns" => 8,
        "recent_tools" => [
          %{"tool" => "bash", "hash" => "same", "ok" => false},
          %{"tool" => "bash", "hash" => "same", "ok" => false},
          %{"tool" => "bash", "hash" => "other", "ok" => false}
        ]
    }

    assert {:high, :persistent_doom_loop} = Cascade.route(doom_turn, :turn)
  end

  test "progress-aware loop guard ignores productive async job waits" do
    args = %{"job_id" => "job_abc123", "job_action" => "wait"}

    recent =
      []
      |> Cascade.record_tool_call("bash", args, false)
      |> Cascade.record_tool_call("bash", args, false)

    assert is_nil(Cascade.loop_nudge(recent, "bash", args))

    failing_cmd = %{"command" => "make broken"}

    recent_fail =
      []
      |> Cascade.record_tool_call("bash", failing_cmd, false)
      |> Cascade.record_tool_call("bash", failing_cmd, false)

    assert Cascade.loop_nudge(recent_fail, "bash", failing_cmd) =~ "loop_guard"
  end

  test "RepoGrounding detects Makefile.config precedence over CMakeLists.txt deterministically",
       %{
         tmp_dir: root
       } do
    File.write!(Path.join(root, "Makefile"), "all:\n\techo ok\n")
    File.write!(Path.join(root, "Makefile.config.example"), "CPU_ONLY := 1\n")
    File.write!(Path.join(root, "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.10)\n")

    File.write!(
      Path.join(root, "README.md"),
      "# Caffe\n\nBuild:\n\ncp Makefile.config.example Makefile.config\nmake all\n"
    )

    summary1 = RepoGrounding.summarize(root)
    summary2 = RepoGrounding.summarize(root)

    # Deterministic (KV-cache stable across runs).
    assert summary1 == summary2

    assert summary1 =~
             "Makefile + Makefile.config (primary documented build; prefer over CMakeLists.txt"

    assert summary1 =~ "readme_build_hint: cp Makefile.config.example Makefile.config"
  end

  test "RepoGrounding detects depth-1 project subdirectories (e.g. /app/caffe/) deterministically",
       %{tmp_dir: root} do
    caffe = Path.join(root, "caffe")
    File.mkdir_p!(caffe)
    File.write!(Path.join(caffe, "Makefile"), "all:\n\techo ok\n")
    File.write!(Path.join(caffe, "Makefile.config.example"), "CPU_ONLY := 1\n")
    File.write!(Path.join(caffe, "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.10)\n")

    summary = RepoGrounding.summarize(root)
    assert is_binary(summary)
    assert byte_size(summary) <= 600
    assert summary =~ "build_conventions (caffe/): Makefile + Makefile.config"
  end

  test "KV-cache prefix audit confirms 100% stability across 60 turns with reasoning escalation" do
    base = [["system", "static prompt + Turn-0 grounding"], ["user", "solve hard task"]]

    turns =
      Enum.scan(1..60, base, fn t, acc ->
        acc ++ [["assistant", "step #{t}"], ["user", "result #{t}"]]
      end)

    audit = Cascade.audit_kv_prefix(turns)
    assert audit.stable? == true
    assert audit.breaks == 0
    assert audit.prefix_hit_rate == 1.0
  end
end
