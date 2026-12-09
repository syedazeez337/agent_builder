defmodule AB.Harness.ExternalPluginsTest do
  use ExUnit.Case, async: true

  alias AB.Data.Contracts
  alias AB.Harness
  alias AB.Harness.{Event, Result}
  alias AB.Harness.Plugins.{Agy, ClaudeCode, Codex}

  @moduletag :tmp_dir

  defp make_fake_bin(root, names) do
    bin_dir = Path.join(root, "bin")
    File.mkdir_p!(bin_dir)

    ext =
      case :os.type() do
        {:win32, _} -> ".exe"
        _ -> ""
      end

    for name <- names do
      path = Path.join(bin_dir, name <> ext)
      File.write!(path, "stub")
      File.chmod!(path, 0o755)
    end

    bin_dir
  end

  describe "discovery and version checks" do
    test "accepts valid version, rejects old version, missing binary, and unparseable output", %{
      tmp_dir: root
    } do
      bin_dir = make_fake_bin(root, ["claude"])
      empty_dir = make_fake_bin(Path.join(root, "empty"), [])

      assert {:ok, ok_info} =
               ClaudeCode.discover(
                 path: bin_dir,
                 version_probe: fn _path -> {:ok, "claude 1.4.2 (build 99)"} end
               )

      assert ok_info.available?
      assert ok_info.version == "1.4.2"

      assert {:ok, old_info} =
               ClaudeCode.discover(
                 path: bin_dir,
                 version_probe: fn _ -> {:ok, "claude 0.9.5"} end
               )

      refute old_info.available?
      assert old_info.reason == {:unsupported_version, "0.9.5", "1.0.0"}

      assert {:ok, bad_info} =
               ClaudeCode.discover(
                 path: bin_dir,
                 version_probe: fn _ -> {:ok, "no-version-here"} end
               )

      refute bad_info.available?
      assert bad_info.reason == :unparseable_version

      assert {:ok, missing_info} = Codex.discover(path: empty_dir)
      refute missing_info.available?
      assert {:not_found, _} = missing_info.reason
    end

    test "discover_all/1 returns native as available even when no external CLIs exist", %{
      tmp_dir: root
    } do
      empty_dir = make_fake_bin(root, [])
      infos = Harness.discover_all(path: empty_dir)
      assert length(infos) == 7
      native = Enum.find(infos, &(&1.id == "native"))
      assert native.available?

      externals = Enum.reject(infos, &(&1.id == "native"))
      assert Enum.all?(externals, &(not &1.available?))
    end
  end

  describe "recorded stream execution" do
    test "ClaudeCode parses recorded stream-json with tool calls and malformed drift lines", %{
      tmp_dir: wt
    } do
      parent = self()

      recorded = [
        ~s({"type":"system","subtype":"init","session_id":"sess-cc-1"}),
        "not valid json at all (protocol drift W9)",
        ~s({"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Read"},{"type":"text","text":"All tests pass."}]}}),
        ~s({"type":"unknown_future_event","payload":123}),
        ~s({"type":"result","subtype":"success","is_error":false,"session_id":"sess-cc-1","result":"Implemented feature and verified tests.","duration_ms":420,"usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":20}})
      ]

      brief = %{
        task: "Implement feature X",
        worktree: wt,
        on_event: fn ev -> send(parent, {:ev, ev}) end
      }

      assert {:ok, %Result{} = res} =
               Harness.run(:claude_code, brief,
                 recorded_stream: recorded,
                 exit_code: 0,
                 plugin_version: "1.4.2"
               )

      assert res.plugin == "claude_code"
      assert res.status == :completed
      assert res.session_id == "sess-cc-1"
      assert res.usage["input_tokens"] == 100
      assert res.usage["output_tokens"] == 50
      assert res.usage["cache_read_tokens"] == 20
      assert res.metadata["malformed_lines"] == 1
      assert {:ok, _} = Contracts.validate_plugin_result(res.contract)

      assert_receive {:ev, %Event{type: :tool_call, payload: %{"tool" => "Read"}}}
      assert_receive {:ev, %Event{type: :text, payload: %{"text" => "All tests pass."}}}
    end

    test "Codex parses recorded exec --json stream for both success and failure", %{tmp_dir: wt} do
      ok_stream = [
        ~s({"type":"thread.started","thread_id":"thr-1"}),
        ~s({"type":"item.completed","item":{"type":"command_execution","command":"mix test","exit_code":0}}),
        ~s({"type":"item.completed","item":{"type":"agent_message","text":"Done."}}),
        ~s({"type":"turn.completed","usage":{"input_tokens":80,"output_tokens":30,"cached_input_tokens":10}})
      ]

      assert {:ok, %Result{status: :completed, session_id: "thr-1"} = ok_res} =
               Harness.run(:codex, %{task: "Fix bug", worktree: wt},
                 recorded_stream: ok_stream,
                 exit_code: 0
               )

      assert {:ok, _} = Contracts.validate_plugin_result(ok_res.contract)

      fail_stream = [
        ~s({"type":"thread.started","thread_id":"thr-2"}),
        ~s({"type":"turn.failed","error":{"message":"rate limit exceeded"}})
      ]

      assert {:ok, %Result{status: :failed} = fail_res} =
               Harness.run(:codex, %{task: "Fix bug", worktree: wt},
                 recorded_stream: fail_stream,
                 exit_code: 1
               )

      assert fail_res.error["message"] =~ "rate limit"
      assert {:ok, _} = Contracts.validate_plugin_result(fail_res.contract)
    end

    test "Agy parses recorded stream-json including blocked and truncated unknown streams", %{
      tmp_dir: wt
    } do
      blocked_stream = [
        ~s({"type":"init","conversation_id":"conv-1"}),
        ~s({"type":"message","text":"Need approval on schema change."}),
        ~s({"type":"result","status":"blocked","summary":"Awaiting owner decision"})
      ]

      assert {:ok, %Result{status: :blocked, session_id: "conv-1"} = blocked} =
               Harness.run(:agy, %{task: "Review", worktree: wt, mode: :review},
                 recorded_stream: blocked_stream,
                 exit_code: 0
               )

      assert {:ok, _} = Contracts.validate_plugin_result(blocked.contract)

      # Truncated stream with nil exit code -> :unknown
      assert {:ok, %Result{status: :unknown} = unknown} =
               Harness.run(:agy, %{task: "Review", worktree: wt},
                 recorded_stream: [~s({"type":"init","conversation_id":"conv-2"})],
                 exit_code: nil
               )

      assert {:ok, _} = Contracts.validate_plugin_result(unknown.contract)
    end

    test "argument builders produce argument lists without shell strings", %{tmp_dir: wt} do
      {:ok, brief} =
        Harness.Brief.new(
          task: "Check $(whoami) & | ;",
          worktree: wt,
          mode: :review,
          config: %{model: "test-m"}
        )

      assert [
               "--print",
               "--output-format",
               "stream-json",
               "--verbose",
               "--model",
               "test-m",
               "--permission-mode",
               "plan",
               _
             ] =
               ClaudeCode.build_args(brief)

      assert ["exec", "--json", "-C", ^wt, "-m", "test-m", "-s", "read-only", _] =
               Codex.build_args(brief)

      assert ["-p", _, "--output-format", "stream-json", "--mode", "plan", "--model", "test-m"] =
               Agy.build_args(brief)

      assert ["run", "--format", "json", "--dir", ^wt, "-m", "test-m", _] =
               AB.Harness.Plugins.OpenCode.build_args(brief)

      {:ok, build_brief} =
        Harness.Brief.new(
          task: "Fix bug",
          worktree: wt,
          mode: :build,
          config: %{model: "opencode/big-pickle"}
        )

      assert [
               "run",
               "--format",
               "json",
               "--dir",
               ^wt,
               "--auto",
               "-m",
               "opencode/big-pickle",
               "Fix bug"
             ] =
               AB.Harness.Plugins.OpenCode.build_args(build_brief)
    end

    test "OpenCode parses recorded JSONL stream and resolves both :opencode and \"opencode\"", %{
      tmp_dir: wt
    } do
      assert {:ok, AB.Harness.Plugins.OpenCode} = Harness.resolve_plugin(:opencode)
      assert {:ok, AB.Harness.Plugins.OpenCode} = Harness.resolve_plugin("opencode")

      ok_stream = [
        ~s({"type":"step_start","sessionID":"ses_123"}),
        ~s({"type":"tool_use","part":{"id":"t1","tool":"edit"}}),
        ~s({"type":"text","part":{"text":"Fixed issue #76."}}),
        ~s({"type":"step_finish","part":{"reason":"stop","tokens":{"input":100,"output":25}}})
      ]

      assert {:ok, %Result{status: :completed, session_id: "ses_123", usage: usage} = res} =
               Harness.run(:opencode, %{task: "Fix bug", worktree: wt},
                 recorded_stream: ok_stream,
                 exit_code: 0
               )

      assert res.report["summary"] == "Fixed issue #76."
      assert usage["input_tokens"] == 100
      assert usage["output_tokens"] == 25
      assert {:ok, _} = Contracts.validate_plugin_result(res.contract)

      err_stream = [
        ~s({"type":"step_start","sessionID":"ses_err"}),
        ~s({"type":"error","error":{"message":"provider unavailable"}})
      ]

      assert {:ok, %Result{status: :failed, error: %{"code" => "opencode_error"}} = fail_res} =
               Harness.run("opencode", %{task: "Fix bug", worktree: wt},
                 recorded_stream: err_stream,
                 exit_code: 1
               )

      assert fail_res.error["message"] == "provider unavailable"
      assert {:ok, _} = Contracts.validate_plugin_result(fail_res.contract)
    end

    test "External.run starts live processes in brief.worktree", %{tmp_dir: wt} do
      sub = Path.join(wt, "nested_wt")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "cwd_marker.txt"), "inside-nested-wt")
      {:ok, brief} = Harness.Brief.new(task: "cwd check", worktree: sub, timeout_ms: 20_000)

      args = [
        "-noshell",
        "-eval",
        ~S|{ok, Bin} = file:read_file("cwd_marker.txt"), io:format("{\"type\":\"result\",\"summary\":\"~s\"}~n", [Bin]), init:stop().|
      ]

      assert {:ok, %Result{status: :completed, report: %{"summary" => "inside-nested-wt"}} = res} =
               Harness.External.run(
                 "agy",
                 brief,
                 "erl",
                 args,
                 &Agy.parse_line/2
               )

      assert {:ok, _} = Contracts.validate_plugin_result(res.contract)
    end

    test "External.run executes a real OS child process with timeout_ms > 60s and survives quiet chunks",
         %{tmp_dir: wt} do
      erl = System.find_executable("erl")
      assert is_binary(erl)
      {:ok, brief} = Harness.Brief.new(task: "Live probe", worktree: wt, timeout_ms: 120_000)

      args = [
        "-noshell",
        "-eval",
        "timer:sleep(120), io:put_chars(\"{\\\"type\\\":\\\"turn.completed\\\"}\\n\"), halt(0)."
      ]

      assert {:ok, %Result{status: :completed, exit_code: 0} = res} =
               Harness.External.run("codex", brief, erl, args, &Codex.parse_line/2,
                 chunk_timeout_ms: 40
               )

      assert {:ok, _} = Contracts.validate_plugin_result(res.contract)
    end
  end
end
