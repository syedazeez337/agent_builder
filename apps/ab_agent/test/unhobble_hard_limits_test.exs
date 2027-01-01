defmodule AB.Agent.UnhobbleHardLimitsTest do
  use ExUnit.Case, async: true

  alias AB.Agent
  alias AB.Agent.{Options, Result}
  alias AB.Agent.Tools.Write
  alias AB.Observe.Clock
  alias AB.Provider.Usage
  alias AB.Tools.{Context, Policy}

  @moduletag :tmp_dir

  defmodule ScriptedAdapter do
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      recorder = Keyword.fetch!(opts, :recorder)
      replies = Keyword.fetch!(opts, :replies)

      index =
        Elixir.Agent.get_and_update(recorder, fn state ->
          {length(state), state ++ [request]}
        end)

      Enum.fetch!(replies, index)
    end
  end

  test "Options defaults unhobble turn, token, wall, task, and system_prompt limits", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "repo")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(worktree)

    large_task = String.duplicate("issue detail line\n", 1_500)
    large_prompt = String.duplicate("system guidance\n", 800)

    assert {:ok, session} = Options.prepare([])

    assert {:ok, %{initial: snap}} =
             Options.with_initial(
               session,
               [
                 root: journal_root,
                 worktree: worktree,
                 task: large_task,
                 system_prompt: large_prompt,
                 provider: :mock
               ],
               journal_root
             )

    assert snap["limits"]["max_turns"] == 200
    assert snap["limits"]["max_tokens"] == 20_000_000
    assert snap["limits"]["wall_ms"] == 1_800_000

    # High ceiling up to 10_000 turns is accepted
    assert {:ok, %{initial: high_snap}} =
             Options.with_initial(
               session,
               [
                 root: journal_root,
                 worktree: worktree,
                 task: "long task",
                 provider: :mock,
                 max_turns: 5_000
               ],
               journal_root
             )

    assert high_snap["limits"]["max_turns"] == 5_000
  end

  test "write_file writes > 1500 bytes, auto-creates parents, and preserves CRLF/LF", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "repo")
    File.mkdir_p!(worktree)

    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["write_file"],
        allowed_effects: [:write],
        path_scopes: [worktree]
      )

    {:ok, actor} = Policy.new_actor("actor-write", role)

    {:ok, ctx} =
      Context.new(
        run_id: AB.Data.ID.new!(),
        actor: actor,
        worktree: worktree,
        metadata: %{agent_owner: self()}
      )

    deadline = Clock.monotonic_time(ctx.clock) + 10_000

    # 1. Write a 20 KB file in a brand-new nested directory
    big_content = String.duplicate("def test_case():\n    assert True\n", 600)
    assert byte_size(big_content) > 15_000

    assert {:ok, msg} =
             Write.call(
               %{"path" => "tests/new_sub/test_big.py", "content" => big_content},
               ctx,
               deadline
             )

    assert msg =~ "File written"
    assert File.read!(Path.join(worktree, "tests/new_sub/test_big.py")) == big_content

    # 2. Existing CRLF file keeps CRLF even when caller sends LF
    crlf_path = Path.join(worktree, "win.txt")
    File.write!(crlf_path, "one\r\ntwo\r\n")

    assert {:ok, _} =
             Write.call(%{"path" => "win.txt", "content" => "alpha\nbeta\n"}, ctx, deadline)

    assert File.read!(crlf_path) == "alpha\r\nbeta\r\n"

    # 3. Existing LF file keeps LF even when caller sends CRLF
    lf_path = Path.join(worktree, "unix.txt")
    File.write!(lf_path, "one\ntwo\n")

    assert {:ok, _} =
             Write.call(%{"path" => "unix.txt", "content" => "alpha\r\nbeta\r\n"}, ctx, deadline)

    assert File.read!(lf_path) == "alpha\nbeta\n"
  end

  test "turn_meter warns BUDGET LOW before hitting max_turns and schema/enoent errors are accurate",
       %{tmp_dir: root} do
    worktree = Path.join(root, "repo")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(worktree)
    File.write!(Path.join(worktree, "hello.txt"), "hi\n")

    recorder = start_supervised!({Elixir.Agent, fn -> [] end})

    replies = [
      # Turn 1: trigger schema validation failure on write_file (missing required content)
      # and enoent on read_file (non-existent path)
      {:ok,
       %AB.Provider.Result{
         content: [
           %{"id" => "bad_schema", "tool" => "write_file", "arguments" => %{"path" => "x.txt"}},
           %{
             "id" => "missing_file",
             "tool" => "read_file",
             "arguments" => %{"path" => "does_not_exist.txt"}
           }
         ],
         stop_reason: :tool_use,
         usage: %Usage{input_tokens: 100, output_tokens: 20},
         target: :openrouter
       }},
      # Turn 2: finish cleanly
      {:ok,
       %AB.Provider.Result{
         content: ["Done cleanly."],
         stop_reason: :end_turn,
         usage: %Usage{input_tokens: 120, output_tokens: 10},
         target: :openrouter
       }}
    ]

    assert {:ok, id, _pid} =
             Agent.start(
               root: journal_root,
               worktree: worktree,
               task: "Test diagnostics and wrap-up meter",
               provider: :openai_compatible,
               model: "test-model",
               max_turns: 4,
               adapter: ScriptedAdapter,
               provider_options: [recorder: recorder, replies: replies],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 10_000

    [_, second_req] = Elixir.Agent.get(recorder, & &1)

    tool_results =
      for {:tool_result, call_id, text} <- second_req.messages, into: %{}, do: {call_id, text}

    schema_msg = Map.fetch!(tool_results, "bad_schema")
    missing_msg = Map.fetch!(tool_results, "missing_file")

    # Schema error reports the actual missing required property (not the generic fallback)
    assert schema_msg =~ "schema validation failed for write_file"
    assert schema_msg =~ "required" or schema_msg =~ "content"
    refute schema_msg =~ "check required fields and types against the tool schema"

    # Missing file error for read_file does NOT give the shell-specific hint
    assert missing_msg =~ "enoent"
    refute missing_msg =~ "For shell, pass only the program name"

    # With max_turns=4 and turn=1 (3 turns left), BUDGET LOW wrap-up warning is shown
    assert missing_msg =~ "BUDGET LOW: finish verification and emit your final answer now"
  end

  test "Turn-0 environment grounding, truthful cache math, parallel list_files, and readable spillovers",
       %{tmp_dir: root} do
    worktree = Path.join(root, "repo")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(Path.join(worktree, "sub"))
    File.write!(Path.join(worktree, "a.txt"), "hello\n")
    File.write!(Path.join(worktree, "sub/b.txt"), "world\n")

    # 1. Turn-0 environment grounding in static base
    assert {:ok, session} = Options.prepare([])

    assert {:ok, %{initial: snap}} =
             Options.with_initial(
               session,
               [root: journal_root, worktree: worktree, task: "check env", provider: :mock],
               journal_root
             )

    assert Enum.any?(snap["base"], fn
             ["system", text] -> text =~ "<environment>" and text =~ "cwd:"
             _ -> false
           end)

    # 2. Parallel list_files calls succeed with zero :already_registered collision,
    #    and emit_turn_usage preserves uncached input_tokens without double subtraction.
    recorder = start_supervised!({Elixir.Agent, fn -> [] end}, id: :par_rec)
    events = start_supervised!({Elixir.Agent, fn -> [] end}, id: :par_ev)

    replies = [
      {:ok,
       %AB.Provider.Result{
         content: [
           %{"id" => "l1", "tool" => "list_files", "arguments" => %{"path" => "."}},
           %{"id" => "l2", "tool" => "list_files", "arguments" => %{"path" => "sub"}}
         ],
         stop_reason: :tool_use,
         usage: %Usage{
           input_tokens: 500,
           output_tokens: 100,
           cache_read_tokens: 2_000,
           cache_write_tokens: 0
         },
         target: :openrouter
       }},
      {:ok,
       %AB.Provider.Result{
         content: ["Done."],
         stop_reason: :end_turn,
         usage: %Usage{input_tokens: 200, output_tokens: 20, cache_read_tokens: 2_500},
         target: :openrouter
       }}
    ]

    assert {:ok, id, _pid} =
             Agent.start(
               root: journal_root,
               worktree: worktree,
               task: "List directories in parallel",
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [recorder: recorder, replies: replies],
               on_event: fn ev -> Elixir.Agent.update(events, &[ev | &1]) end,
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 10_000

    [_, second_req] = Elixir.Agent.get(recorder, & &1)

    tool_results =
      for {:tool_result, call_id, text} <- second_req.messages, into: %{}, do: {call_id, text}

    refute Map.fetch!(tool_results, "l1") =~ "already_registered"
    refute Map.fetch!(tool_results, "l2") =~ "already_registered"
    assert Map.fetch!(tool_results, "l2") =~ "b.txt"

    # Verify turn_usage emitted exact uncached input_tokens (500, NOT max(500 - 2000, 0) = 0!)
    turn_usages =
      Elixir.Agent.get(events, & &1)
      |> Enum.filter(&match?({:turn_usage, _}, &1))

    assert Enum.any?(turn_usages, fn {:turn_usage, u} ->
             u.input_tokens == 500 and u.cache_read_tokens == 2_000
           end)

    # Verify parallel reads emitted :tool_done telemetry events
    tool_dones =
      Elixir.Agent.get(events, & &1)
      |> Enum.filter(&match?({:tool_done, %{tool: "list_files", status: "completed"}}, &1))

    assert length(tool_dones) == 2
  end

  test "ATIF exporter writes redacted incremental JSONL events", %{tmp_dir: root} do
    traj = Path.join(root, "traj/run.jsonl")
    sink = AB.Agent.ATIF.event_sink(traj, "sess-1")

    :ok = AB.Agent.ATIF.append(traj, %{"type" => "session_start", "session_id" => "sess-1"})

    :ok =
      sink.(
        {:turn_usage,
         %{
           turn: 1,
           stop_reason: :end_turn,
           input_tokens: 400,
           output_tokens: 50,
           cache_read_tokens: 1_200,
           cache_write_tokens: 0,
           cost_nano_usd: 1_000_000
         }}
      )

    :ok = sink.({:tool_done, %{id: "c1", tool: "bash", status: "completed", duration_ms: 12}})

    lines = traj |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert length(lines) == 3
    assert Enum.at(lines, 0)["type"] == "session_start"
    assert Enum.at(lines, 1)["uncached_input_tokens"] == 400
    assert Enum.at(lines, 1)["cache_read_tokens"] == 1_200
    assert Enum.at(lines, 2)["tool"] == "bash"
  end
end
