defmodule AB.Tools.Native.ShellTest do
  use ExUnit.Case, async: false

  alias AB.Journal
  alias AB.Tools
  alias AB.Tools.{Context, Native, Policy, Registry, Result, Untrusted}
  alias AB.Tools.Native.Shell
  alias AB.Tools.Testing.MemoryJournal

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    reg = start_supervised!({Registry, max_tools: 16})
    assert :ok = Native.register_all(reg)
    task_sup = start_supervised!({Task.Supervisor, max_children: 8})
    journal_server = start_supervised!(MemoryJournal)
    {:ok, {journal, run} = bound} = MemoryJournal.open_run(journal_server)

    {:ok, role} =
      Policy.new_role(
        name: :worker,
        allowed_tools: :all,
        allowed_effects: [:read, :write, :shell],
        path_scopes: [root],
        allowed_credentials: [:model_api]
      )

    {:ok, actor} = Policy.new_actor("worker-shell-1", role)

    {:ok, context} =
      Context.new(
        run_id: run.id,
        actor: actor,
        worktree: root,
        credentials: %{model_api: "super-secret-model-key-987654321"}
      )

    {:ok,
     root: root,
     reg: reg,
     task_sup: task_sup,
     journal: journal,
     bound: bound,
     run: run,
     context: context}
  end

  test "runs executable directly with literal argv (no shell interpretation) and verified cwd", %{
    root: root,
    reg: reg,
    task_sup: task_sup,
    bound: bound,
    context: context
  } do
    sub = Path.join(root, "sub dir")
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "cwd_marker.txt"), "hello-from-sub")

    tricky_arg = "$(echo pwned) & | ; > should_not_exist.txt"

    eval =
      ~S|{ok, Bin} = file:read_file("cwd_marker.txt"), Args = init:get_plain_arguments(), io:format("~s::~s~n", [Bin, lists:flatten(Args)]), init:stop().|

    assert {:ok, %Result{output: %Untrusted{content: data}, untrusted: true}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval, "-extra", tricky_arg],
                 "cwd" => "sub dir",
                 "timeout_ms" => 20_000
               },
               context,
               registry: reg,
               task_supervisor: task_sup,
               timeout_ms: 25_000
             )

    assert data["exit_code"] == 0
    assert data["truncated"] == false
    assert String.trim(data["output"]) == "hello-from-sub::" <> tricky_arg
    refute File.exists?(Path.join(sub, "should_not_exist.txt"))
  end

  test "launches with clean environment without inherited proxy, git, or secret variables", %{
    root: root,
    reg: reg,
    task_sup: task_sup,
    bound: bound,
    context: context
  } do
    prev_proxy = System.get_env("HTTP_PROXY")
    prev_git = System.get_env("GIT_DIR")
    prev_token = System.get_env("GITHUB_TOKEN")
    prev_custom = System.get_env("AB_INHERITED_LEAK_TEST")

    System.put_env("HTTP_PROXY", "http://127.0.0.1:9999")
    System.put_env("GIT_DIR", Path.join(root, "fake.git"))
    System.put_env("GITHUB_TOKEN", "ghp_inheritedsecrettoken1234567890")
    System.put_env("AB_INHERITED_LEAK_TEST", "should-not-leak")

    on_exit(fn ->
      restore_env("HTTP_PROXY", prev_proxy)
      restore_env("GIT_DIR", prev_git)
      restore_env("GITHUB_TOKEN", prev_token)
      restore_env("AB_INHERITED_LEAK_TEST", prev_custom)
    end)

    eval = ~S"""
    Keys = ["HTTP_PROXY", "GIT_DIR", "GITHUB_TOKEN", "AB_INHERITED_LEAK_TEST", "AB_EXPLICIT_OK"],
    lists:foreach(fun(K) ->
      Val = case os:getenv(K) of false -> "MISSING"; V -> V end,
      io:format("~s=~s~n", [K, Val])
    end, Keys),
    init:stop().
    """

    assert {:ok, %Result{output: %Untrusted{content: data}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval],
                 "cwd" => ".",
                 "env" => %{"AB_EXPLICIT_OK" => "visible"},
                 "timeout_ms" => 20_000
               },
               context,
               registry: reg,
               task_supervisor: task_sup,
               timeout_ms: 25_000
             )

    assert data["exit_code"] == 0
    assert data["output"] =~ "HTTP_PROXY=MISSING"
    assert data["output"] =~ "GIT_DIR=MISSING"
    assert data["output"] =~ "GITHUB_TOKEN=MISSING"
    assert data["output"] =~ "AB_INHERITED_LEAK_TEST=MISSING"
    assert data["output"] =~ "AB_EXPLICIT_OK=visible"
  end

  test "refuses credentials in argv, stdin, and env overrides before launch", %{
    reg: reg,
    task_sup: task_sup,
    bound: bound,
    context: context
  } do
    secret = "super-secret-model-key-987654321"
    gh_token = "ghp_0123456789abcdef0123456789abcdef"

    opts = [registry: reg, task_supervisor: task_sup]

    assert {:error, {:tool_failed, %Untrusted{content: :credential_in_input}, _}} =
             Tools.dispatch(
               bound,
               "shell",
               %{"command" => "erl", "args" => ["-noshell", "-eval", secret], "cwd" => "."},
               context,
               opts
             )

    assert {:error, {:tool_failed, %Untrusted{content: :credential_in_input}, _}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", "init:stop()."],
                 "cwd" => ".",
                 "stdin" => gh_token
               },
               context,
               opts
             )

    for bad_key <- ["HTTP_PROXY", "GIT_DIR", "MY_API_TOKEN", "LD_PRELOAD"] do
      assert {:error, {:tool_failed, %Untrusted{content: {:forbidden_env_key, ^bad_key}}, _}} =
               Tools.dispatch(
                 bound,
                 "shell",
                 %{
                   "command" => "erl",
                   "args" => ["-noshell", "-eval", "init:stop()."],
                   "cwd" => ".",
                   "env" => %{bad_key => "val"}
                 },
                 context,
                 opts
               )
    end

    assert {:error, {:tool_failed, %Untrusted{content: :credential_in_input}, _}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", "init:stop()."],
                 "cwd" => ".",
                 "env" => %{"SAFE_VAR" => gh_token}
               },
               context,
               opts
             )
  end

  test "reports confirmed exit status when output is truncated, and redacts secrets + invalid UTF-8",
       %{
         reg: reg,
         task_sup: task_sup,
         bound: bound,
         context: context
       } do
    opts = [registry: reg, task_supervisor: task_sup, timeout_ms: 25_000]

    assert {:ok, %Result{output: %Untrusted{content: data}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => [
                   "-noshell",
                   "-eval",
                   ~S|io:put_chars(lists:duplicate(500, $A)), halt(7).|
                 ],
                 "cwd" => ".",
                 "max_output_bytes" => 64,
                 "timeout_ms" => 20_000
               },
               context,
               opts
             )

    assert data["exit_code"] == 7
    assert data["truncated"] == true
    assert data["bytes_read"] == 500
    assert data["bytes_returned"] == 64
    assert byte_size(data["output"]) == 64

    assert {:ok, %Result{output: %Untrusted{content: redacted}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => [
                   "-noshell",
                   "-eval",
                   ~S|Tok = lists:concat(["ghp_", "0123456789abcdef0123456789abcdef"]), io:setopts(standard_io, [{encoding, latin1}]), file:write(standard_io, [<<255, 254, " token=">>, Tok]), init:stop().|
                 ],
                 "cwd" => ".",
                 "timeout_ms" => 20_000
               },
               context,
               opts
             )

    assert redacted["exit_code"] == 0
    assert String.valid?(redacted["output"])
    assert redacted["output"] =~ "[REDACTED]"
    refute redacted["output"] =~ "ghp_0123456789abcdef"
  end

  test "returns confirmed output_limit_exceeded error when output exceeds hard process output ceiling",
       %{
         reg: reg,
         task_sup: task_sup,
         journal: journal,
         bound: bound,
         context: context
       } do
    eval = ~S"""
    Chunk = binary:copy(<<"X">>, 65536),
    lists:foreach(fun(_) -> file:write(standard_io, Chunk) end, lists:seq(1, 30)),
    init:stop().
    """

    assert {:error,
            {:tool_failed,
             %Untrusted{
               content: %{
                 "error" => "output_limit_exceeded",
                 "cleanup_confirmed" => true,
                 "truncated" => true
               }
             }, _intent_id}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval],
                 "cwd" => ".",
                 "max_output_bytes" => 64,
                 "timeout_ms" => 20_000
               },
               context,
               registry: reg,
               task_supervisor: task_sup,
               timeout_ms: 25_000
             )

    assert {:ok, []} = Journal.list_unresolved(journal, 0, 10, 5_000)
  end

  test "survives silence longer than a single 5s poll slice and reports confirmed exit status", %{
    reg: reg,
    task_sup: task_sup,
    bound: bound,
    context: context
  } do
    eval = ~S|timer:sleep(5500), io:put_chars("after-silence"), init:stop().|

    assert {:ok, %Result{output: %Untrusted{content: data}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval],
                 "cwd" => ".",
                 "timeout_ms" => 20_000
               },
               context,
               registry: reg,
               task_supervisor: task_sup,
               timeout_ms: 25_000
             )

    assert data["exit_code"] == 0
    assert data["output"] == "after-silence"
  end

  test "per-command timeout with confirmed cleanup returns recoverable error with redacted partial output",
       %{
         root: root,
         reg: reg,
         task_sup: task_sup,
         journal: journal,
         bound: bound,
         context: context
       } do
    sentinel = Path.join(root, "child_started.txt")

    eval = ~S"""
    ok = file:write_file("child_started.txt", <<"started">>),
    Tok = lists:concat(["ghp_", "0123456789abcdef0123456789abcdef"]),
    io:format("partial-before-timeout ~s~n", [Tok]),
    timer:sleep(60000).
    """

    started_ms = System.monotonic_time(:millisecond)

    assert {:error, {:tool_failed, %Untrusted{content: err}, _intent_id}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval],
                 "cwd" => ".",
                 "timeout_ms" => 2_500
               },
               context,
               registry: reg,
               task_supervisor: task_sup,
               timeout_ms: 15_000
             )

    elapsed_ms = System.monotonic_time(:millisecond) - started_ms
    assert elapsed_ms >= 2_000
    assert File.read!(sentinel) == "started"
    assert err["error"] == "command_timeout"
    assert err["timeout_ms"] == 2_500
    assert err["cleanup_confirmed"] == true
    assert err["output"] =~ "partial-before-timeout"
    assert err["output"] =~ "[REDACTED]"
    refute err["output"] =~ "ghp_0123456789abcdef"
    assert {:ok, []} = Journal.list_unresolved(journal, 0, 10, 5_000)
  end

  test "run deadline timeout interrupts dispatch and leaves effect unknown in the journal", %{
    root: root,
    reg: reg,
    task_sup: task_sup,
    journal: journal,
    bound: bound,
    context: context
  } do
    sentinel = Path.join(root, "deadline_started.txt")

    eval = ~S"""
    ok = file:write_file("deadline_started.txt", <<"started">>),
    timer:sleep(60000).
    """

    result =
      Tools.dispatch(
        bound,
        "shell",
        %{
          "command" => "erl",
          "args" => ["-noshell", "-eval", eval],
          "cwd" => ".",
          "timeout_ms" => 30_000
        },
        context,
        registry: reg,
        task_supervisor: task_sup,
        timeout_ms: 3_500
      )

    assert match?({:error, {:interrupted, :timeout, _intent_id}}, result) or
             match?({:error, {:unknown_effect, _intent_id}}, result)

    assert File.read!(sentinel) == "started"
    assert {:ok, [_unresolved_intent]} = Journal.list_unresolved(journal, 0, 10, 5_000)
  end

  test "then chain executes sequential argv steps, stops on non-zero exit, and blocks secrets upfront",
       %{
         root: root,
         reg: reg,
         task_sup: task_sup,
         bound: bound,
         context: context
       } do
    opts = [registry: reg, task_supervisor: task_sup, timeout_ms: 25_000]

    assert {:ok, %Result{output: %Untrusted{content: data}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", ~S|io:put_chars("step1"), init:stop().|],
                 "cwd" => ".",
                 "timeout_ms" => 20_000,
                 "then" => [
                   %{
                     "command" => "erl",
                     "args" => ["-noshell", "-eval", ~S|io:put_chars("step2"), halt(3).|]
                   },
                   %{
                     "command" => "erl",
                     "args" => [
                       "-noshell",
                       "-eval",
                       ~S|file:write_file("should_not_run.txt", <<"x">>), init:stop().|
                     ]
                   }
                 ]
               },
               context,
               opts
             )

    assert data["exit_code"] == 3
    assert data["steps_completed"] == 2
    assert data["steps_total"] == 3
    assert data["output"] =~ "step1"
    assert data["output"] =~ "step2"
    refute File.exists?(Path.join(root, "should_not_run.txt"))

    # Credential in a follow-up step is rejected before step 1 runs.
    assert {:error, {:tool_failed, %Untrusted{content: :credential_in_input}, _}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => [
                   "-noshell",
                   "-eval",
                   ~S|file:write_file("step1_ran.txt", <<"x">>), init:stop().|
                 ],
                 "cwd" => ".",
                 "then" => [
                   %{
                     "command" => "erl",
                     "args" => ["-noshell", "-eval", "super-secret-model-key-987654321"]
                   }
                 ]
               },
               context,
               opts
             )

    refute File.exists?(Path.join(root, "step1_ran.txt"))
  end

  test "policy refuses shell tool for roles without :shell effect and rejects out-of-scope cwd",
       %{
         root: root,
         reg: reg,
         task_sup: task_sup,
         bound: bound,
         run: run,
         context: context
       } do
    {:ok, reader_role} =
      Policy.new_role(
        name: :reviewer,
        allowed_tools: :all,
        allowed_effects: [:read],
        path_scopes: [root],
        allowed_credentials: []
      )

    {:ok, reader_actor} = Policy.new_actor("reviewer-1", reader_role)
    {:ok, reader_ctx} = Context.new(run_id: run.id, actor: reader_actor, worktree: root)

    opts = [registry: reg, task_supervisor: task_sup]

    assert {:error, {:forbidden, {:effect_class, :shell}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", "init:stop()."],
                 "cwd" => "."
               },
               reader_ctx,
               opts
             )

    assert {:error, {:forbidden, {:path_outside_scope, _}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", "init:stop()."],
                 "cwd" => ".."
               },
               context,
               opts
             )

    assert Shell.effect_class() == :shell
    assert Shell.path_fields() == ["cwd"]
    assert Shell.untrusted_output?() == true
  end

  test "shell redacts secrets straddling the max_output_bytes truncation boundary",
       %{reg: reg, task_sup: task_sup, bound: bound, context: context} do
    # 54 bytes of padding + space + 40-byte token straddling max_output_bytes: 72
    eval =
      "io:put_chars(lists:duplicate(54, $A) ++ \" ghp_\" ++ lists:duplicate(36, $X) ++ \" TAIL\"), init:stop()."

    assert {:ok, %Result{output: %Untrusted{content: out}}} =
             Tools.dispatch(
               bound,
               "shell",
               %{
                 "command" => "erl",
                 "args" => ["-noshell", "-eval", eval],
                 "cwd" => ".",
                 "max_output_bytes" => 72
               },
               context,
               registry: reg,
               task_supervisor: task_sup
             )

    assert out["truncated"] == true
    assert byte_size(out["output"]) <= 72
    refute String.contains?(out["output"], "ghp_")
    refute String.contains?(out["output"], "XXXXX")
    assert String.contains?(out["output"], "[REDACTED]")
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
