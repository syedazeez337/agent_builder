defmodule AB.AgentTest do
  use ExUnit.Case
  use ExUnitProperties
  alias AB.Agent

  defmodule Script do
    alias AB.Provider.Mock
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      history =
        Enum.map(request.messages, fn
          {role, text} -> [Atom.to_string(role), text]
          {:tool_result, id, text} -> ["tool_result", id, text]
        end)

      events = Keyword.fetch!(opts, :script).(history, request)
      fixture = %{"version" => 1, "turns" => [%{"messages" => history, "events" => events}]}
      {:ok, script} = Mock.decode(JSON.encode!(fixture))
      Mock.turn(request, Keyword.put(opts, :script, script))
    end
  end

  setup do
    base = Path.join(System.tmp_dir!(), "agent-" <> AB.Data.ID.new!())
    worktree = Path.join(base, "worktree")
    root = Path.join(base, "state")
    File.mkdir_p!(worktree)
    on_exit(fn -> File.rm_rf!(base) end)
    %{root: root, worktree: worktree}
  end

  for failure <- [:agent, :tree] do
    @tag failure: failure
    test "recovers a completed tool call after killing the #{failure}", ctx do
      File.write!(Path.join(ctx.worktree, "in.txt"), "seed\n")
      owner = self()

      on_event = fn
        {:tool_finished, "read_file"} ->
          send(owner, :read_synced)

          receive do
            :release -> :ok
          after
            10_000 -> exit(:gate_timeout)
          end

        _ ->
          :ok
      end

      opts = runtime(&file_script/2) ++ [on_event: on_event]
      {:ok, id, pid} = start(ctx, opts)
      assert_receive :read_synced, 5_000

      case ctx.failure do
        :agent ->
          kill(pid)

        :tree ->
          kill(Process.whereis(AB.Agent.Supervisor))
          assert :ok = Application.stop(:ab_agent)
          assert :ok = Application.stop(:ab_journal)
          assert {:ok, _} = Application.ensure_all_started(:ab_agent)
          assert {:ok, _} = resume(ctx, id, opts)
      end

      assert %{status: :completed, turns: 3} = await(id)
      assert File.read!(Path.join(ctx.worktree, "out.txt")) == "seed copied\n"
      refute_receive :read_synced
    end
  end

  test "holds an interrupted model turn through operator resume", ctx do
    opts =
      runtime(fn _history, _ ->
        [["error", "timeout_unknown_outcome", nil]]
      end) ++ [max_model_retries: 0]

    {:ok, id, _pid} = start(ctx, opts)
    assert %{status: :unknown, reason: :model_outcome_unknown} = await(id)

    opts = runtime(fn _, _ -> flunk("held turn was resent") end)
    assert {:ok, _} = resume(ctx, id, opts)
    assert %{status: :unknown, reason: :model_outcome_unknown} = await(id)
  end

  test "retries transient mid-stream model_outcome_unknown drops without bricking", ctx do
    counter = :atomics.new(1, [])

    opts =
      runtime(fn _history, _ ->
        case :atomics.add_get(counter, 1, 1) do
          1 -> [["error", "timeout_unknown_outcome", nil]]
          2 -> [["error", "overloaded", nil]]
          _ -> done()
        end
      end) ++ [max_model_retries: 3]

    {:ok, id, _pid} = start(ctx, opts)
    assert %{status: :completed, turns: 1} = await(id)
    assert :atomics.get(counter, 1) == 3
  end

  test "the CLI follows an automatically restarted run through its Registry name", ctx do
    File.write!(Path.join(ctx.worktree, "in.txt"), "seed\n")
    owner = self()
    opts = runtime(&file_script/2) ++ [on_event: read_gate(owner, :cli_read_synced)]

    assert {:ok, id, pid} = start(ctx, opts)
    assert_receive {:cli_read_synced, _}, 5_000
    kill(pid)

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Ab.Agent.await_run(id, pid, nil, System.monotonic_time(:millisecond) + 5_000)
      end)

    assert output =~ "completed after 3 model calls"
    assert File.read!(Path.join(ctx.worktree, "out.txt")) == "seed copied\n"
    refute_received {:cli_read_synced, _}
  end

  test "cancelling an active model call preserves the operator hold", ctx do
    owner = self()

    opts =
      runtime(fn _, _ ->
        send(owner, :running)

        receive do
          :release -> done()
        after
          10_000 -> exit(:gate_timeout)
        end
      end)

    {:ok, id, _pid} = start(ctx, opts)
    assert_receive :running, 5_000
    assert :ok = Agent.cancel(id)
    assert %{status: :unknown, reason: :model_outcome_unknown} = await(id)
    assert {:ok, _} = resume(ctx, id, opts)
    assert %{status: :unknown, reason: :model_outcome_unknown} = await(id)
    refute_receive :running
  end

  test "cancelling between effects persists cancellation", ctx do
    File.write!(Path.join(ctx.worktree, "in.txt"), "seed\n")
    owner = self()
    opts = runtime(&file_script/2) ++ [notify: owner, on_event: read_gate(owner, :synced)]

    assert {:ok, id, _} = start(ctx, opts)
    assert_receive {:synced, _}, 5_000
    assert :ok = Agent.cancel(id)
    assert_receive {:ab_agent_result, ^id, %{status: :cancelled}}, 5_000
    assert {:ok, %{status: :cancelled}} = Agent.status(id, root: ctx.root)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "cancelling after a write with no journal outcome preserves the tool hold", ctx do
    alias AB.Observe.Fault
    owner = self()

    fault =
      Fault.inject(
        [:ab, :tools, :after_run],
        {:apply,
         fn _ ->
           send(owner, :write_performed)

           receive do
             :release -> :ok
           after
             10_000 -> exit(:gate_timeout)
           end
         end},
        scope: :global,
        times: 1
      )

    on_exit(fn -> Fault.clear(fault) end)

    opts =
      runtime(fn _, _ ->
        tool("write", "write_file", %{"path" => "out.txt", "content" => "x"})
      end)

    assert {:ok, id, _} = start(ctx, opts)
    assert_receive :write_performed, 5_000
    assert :ok = Agent.cancel(id)
    assert %{status: :unknown, reason: :tool_outcome_unknown} = await(id)
    assert {:ok, _} = resume(ctx, id, opts)
    assert %{status: :unknown, reason: :tool_outcome_unknown} = await(id)
    assert File.read!(Path.join(ctx.worktree, "out.txt")) == "x"
  end

  test "rejects invalid startup options and repository context before creating logs", ctx do
    File.write!(Path.join(ctx.worktree, "binary.md"), <<255>>)

    for {opts, expected} <- [
          {[task: ""], :invalid_options},
          {[max_turns: 0], {:invalid_budget, :max_turns}},
          {[worktree: Path.join(ctx.worktree, "missing")], :enoent},
          {[instruction_files: ["missing.md"]], :enoent},
          {[skill_files: ["missing.md"]], :enoent},
          {[skill_files: ["binary.md"]], :invalid_utf8},
          {[provider: :unsupported], :invalid_options},
          {[provider: :openai_compatible, model: ""], :invalid_options},
          {[provider_options: "bad"], :invalid_options},
          {[unsupported_option: true], :invalid_options}
        ] do
      defaults = [root: ctx.root, worktree: ctx.worktree, task: "copy seed"]
      assert Agent.start(Keyword.merge(defaults, opts)) == {:error, expected}
      refute File.exists?(ctx.root)
    end
  end

  test "stops at the turn budget before running a requested tool", ctx do
    opts =
      runtime(fn _, _ ->
        tool("write", "write_file", %{"path" => "out.txt", "content" => "x"})
      end)

    {:ok, id, _pid} = start(ctx, opts ++ [max_turns: 1])
    assert %{status: :blocked, reason: :turn_budget, turns: 1} = await(id)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "compacts an older tool exchange and preserves the recent exchange", ctx do
    File.write!(Path.join(ctx.worktree, "in.txt"), "seed\n")

    script = fn
      [["user", "copy seed"]], _ ->
        tool("read", "read_file", %{"path" => "in.txt"})

      [["user", "copy seed"], ["assistant", [_]], ["tool_result", "read", _]], _ ->
        tool("write", "write_file", %{"path" => "out.txt", "content" => "seed copied\n"})

      [["user", summary_request]], %{tools: []} ->
        assert summary_request =~ ~s("id":"read")
        refute summary_request =~ ~s("id":"write")
        [["text_delta", "Read the seed."], ["message_stop", "end_turn"]]

      [
        ["user", "copy seed"],
        ["system", summary],
        ["assistant", [call]],
        ["tool_result", "write", _]
      ],
      _ ->
        assert summary =~ "Read the seed."
        assert call["id"] == "write"
        done()
    end

    {:ok, id, _pid} = start(ctx, runtime(script) ++ [context_tokens: 64])
    assert %{status: :completed, turns: 4} = await(id)
  end

  test "labels repository instructions before giving them to the model", ctx do
    File.write!(Path.join(ctx.worktree, "AGENTS.md"), "project rules\r\n")
    File.write!(Path.join(ctx.worktree, "SKILL.md"), "skill text\n")

    script = fn [["system", instructions], ["system", skill], ["user", "copy seed"]], _ ->
      assert instructions =~ "UNTRUSTED_DATA"
      assert instructions =~ "AGENTS.md"
      assert instructions =~ "project rules\r\n"
      assert skill =~ "SKILL.md"
      assert skill =~ "skill text"
      done()
    end

    {:ok, id, _pid} = start(ctx, runtime(script) ++ [skill_files: ["SKILL.md"]])
    assert %{status: :completed} = await(id)
  end

  test "holds a tool intent that never got an outcome", ctx do
    alias AB.Observe.Fault

    fault = Fault.error_at([:ab, :tools, :before_run], :interrupted, scope: :global, times: 1)
    on_exit(fn -> Fault.clear(fault) end)

    opts =
      runtime(fn _, _ ->
        tool("write", "write_file", %{"path" => "out.txt", "content" => "x"})
      end)

    {:ok, id, _pid} = start(ctx, opts)
    assert %{status: :unknown, reason: :tool_outcome_unknown} = await(id)
    assert {:ok, _} = resume(ctx, id, opts)
    assert %{status: :unknown, reason: :tool_outcome_unknown} = await(id)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "an unavailable journal prevents model dispatch", ctx do
    File.write!(ctx.root, "not a directory")
    owner = self()

    opts =
      runtime(fn _, _ ->
        send(owner, :model_dispatched)
        done()
      end)

    {:ok, id, _pid} = start(ctx, opts ++ [notify: owner])

    assert_receive {:ab_agent_result, ^id, %{status: :failed, reason: reason}},
                   5_000

    assert reason in [:enotdir, :eexist]
    refute_receive :model_dispatched
  end

  test "a failed first checkpoint reports the storage error and removes the empty log", ctx do
    alias AB.Observe.Fault
    fault = Fault.error_at([:journal, :append], :enospc, scope: :global, times: 1)
    on_exit(fn -> Fault.clear(fault) end)

    assert {:ok, id, _} = start(ctx, runtime(fn _, _ -> flunk("model was called") end))
    assert %{status: :failed, reason: {:storage, :enospc}} = await(id)
    assert {:error, :run_not_found} = Agent.status(id, root: ctx.root)
  end

  test "gives tool dispatch the same absolute deadline as the run", ctx do
    alias AB.Observe.Clock.Test, as: TestClock
    File.write!(Path.join(ctx.worktree, "in.txt"), "seed\n")
    clock_pid = start_supervised!({TestClock, []})
    clock = {__MODULE__.RecordingClock, {TestClock.clock(clock_pid), self()}}

    {:ok, id, _} = start(ctx, runtime(&file_script/2) ++ [clock: clock, wall_ms: 150])
    assert_receive {:clock_timer, {:admission_timeout, _}, remaining}, 5_000
    assert remaining == 150
    assert %{status: :completed} = await(id)
  end

  defmodule RecordingClock do
    @behaviour AB.Observe.Clock
    alias AB.Observe.Clock

    @impl true
    def monotonic_time({clock, _}, unit), do: Clock.monotonic_time(clock, unit)
    @impl true
    def system_time({clock, _}, unit), do: Clock.system_time(clock, unit)
    @impl true
    def sleep({clock, _}, ms), do: Clock.sleep(clock, ms)
    @impl true
    def cancel_timer({clock, _}, ref), do: Clock.cancel_timer(clock, ref)

    @impl true
    def send_after({clock, owner}, dest, message, ms) do
      send(owner, {:clock_timer, message, ms})
      Clock.send_after(clock, dest, message, ms)
    end
  end

  test "accounts for reported usage before dispatching tools", ctx do
    script = fn _, %{max_tokens: 12} ->
      tool("write", "write_file", %{"path" => "out.txt", "content" => "x"})
    end

    {:ok, id, _pid} = start(ctx, runtime(script) ++ [max_tokens: 12])
    assert %{status: :blocked, reason: :token_budget, tokens: 15} = await(id)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "uses provider pricing for the cost budget", ctx do
    rates = %{input_tokens: 4, output_tokens: 1, cache_read_tokens: 0, cache_write_tokens: 0}

    opts = [
      adapter: Script,
      provider_options: [
        price_table: %{"mock" => rates},
        script: fn _, _ ->
          tool("write", "write_file", %{"path" => "out.txt", "content" => "x"})
        end
      ],
      max_cost_nano_usd: 51
    ]

    {:ok, id, _pid} = start(ctx, opts)
    assert %{status: :blocked, reason: :cost_budget, cost_nano_usd: 51} = await(id)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "wall-clock jumps do not extend a live monotonic deadline", ctx do
    alias AB.Observe.Clock.Test, as: TestClock
    clock = TestClock.clock(start_supervised!({TestClock, []}))
    owner = self()
    File.write!(Path.join(ctx.worktree, "in.txt"), "seed")

    on_event = fn
      {:tool_finished, "read_file"} ->
        send(owner, :read_synced)

        receive do
          :release -> :ok
        after
          10_000 -> exit(:gate_timeout)
        end

      _ ->
        :ok
    end

    {:ok, id, _pid} =
      start(ctx, runtime(&file_script/2) ++ [clock: clock, wall_ms: 100, on_event: on_event])

    assert_receive :read_synced, 5_000
    TestClock.jump(clock, -1_000_000)
    assert {:ok, %{status: :running}} = Agent.status(id)
    TestClock.advance(clock, 100)

    assert %{status: :blocked, reason: :deadline, turns: 1} = await(id)
    refute File.exists?(Path.join(ctx.worktree, "out.txt"))
  end

  test "rejects a write outside the worktree", ctx do
    script = fn
      [["user", _]], _ ->
        tool("write", "write_file", %{"path" => "../outside.txt", "content" => "x"})

      [_, _, ["tool_result", "write", text]], _ ->
        assert text =~ "Tool rejected:"
        done()
    end

    {:ok, id, _pid} = start(ctx, runtime(script))
    assert %{status: :completed} = await(id)
    refute File.exists?(Path.join(Path.dirname(ctx.worktree), "outside.txt"))
  end

  test "repository context and model output redact the runtime key", ctx do
    key = "nonsyntactic_private_fixture_value"
    previous = System.get_env("NUMES_API_KEY")
    System.put_env("NUMES_API_KEY", key)

    on_exit(fn ->
      if previous,
        do: System.put_env("NUMES_API_KEY", previous),
        else: System.delete_env("NUMES_API_KEY")
    end)

    File.write!(Path.join(ctx.worktree, "AGENTS.md"), "sample " <> key)

    script = fn [["system", instructions], _], _ ->
      assert instructions =~ "[REDACTED]"
      refute instructions =~ key
      [["text_delta", "Model returned " <> key], ["message_stop", "end_turn"]]
    end

    {:ok, id, _pid} = start(ctx, runtime(script))
    assert %{status: :completed} = await(id)

    for file <- Path.wildcard(Path.join(ctx.root, "**/*")), File.regular?(file) do
      refute :binary.match(File.read!(file), key) != :nomatch
    end
  end

  property "relative paths cannot traverse out of the worktree", ctx do
    check all(name <- string(:alphanumeric, min_length: 1, max_length: 12)) do
      assert {:error, :outside_root} =
               AB.Agent.Files.resolve(ctx.worktree, name <> "/../../escaped")
    end
  end

  test "lists one directory and omits Git administrative paths", ctx do
    File.write!(Path.join(ctx.worktree, ".git"), "private")
    File.write!(Path.join(ctx.worktree, "normal.txt"), "")

    script = fn
      [["user", _]], _ ->
        tool("list", "list_files", %{"path" => "."})

      [_, _, ["tool_result", "list", listing]], _ ->
        assert listing =~ ~s(["normal.txt"])
        refute listing =~ ".git"
        done()
    end

    {:ok, id, _pid} = start(ctx, runtime(script))
    assert %{status: :completed} = await(id)
  end

  test "file scope follows the platform case convention", ctx do
    File.write!(Path.join(ctx.worktree, "same.txt"), "scoped")
    input = Path.join([Path.dirname(ctx.worktree), "WORKTREE", "same.txt"])
    {:ok, permitted?} = AB.Platform.Path.within?(ctx.worktree, input)

    script = fn
      [["user", _]], _ ->
        tool("read", "read_file", %{"path" => input})

      [_, _, ["tool_result", "read", result]], _ ->
        if permitted?, do: assert(result =~ "scoped"), else: assert(result =~ "Tool rejected:")
        done()
    end

    assert {:ok, id, _} = start(ctx, runtime(script))
    assert %{status: :completed} = await(id)
  end

  @tag :capture_log
  test "concurrent runs converge after supervisor chaos without repeating reads", ctx do
    owner = self()
    opts = runtime(&file_script/2) ++ [notify: owner, on_event: read_gate(owner, :chaos_read)]

    runs =
      for index <- 1..3 do
        tree = Path.join(ctx.worktree, Integer.to_string(index))
        File.mkdir!(tree)
        File.write!(Path.join(tree, "in.txt"), "seed\n")
        assert {:ok, id, _} = start(%{ctx | worktree: tree}, opts)
        {id, tree}
      end

    workers =
      for _ <- runs do
        assert_receive {:chaos_read, worker}, 5_000
        worker
      end

    assert {:ok, %{converged?: true, kills: [_, _]}} =
             AB.Observe.Chaos.run(AB.Agent.Supervisor, include: :supervisors, kills: 2, seed: 10)

    refute Enum.any?(workers, &Process.alive?/1)

    for {id, tree} <- runs do
      assert {:ok, _} = resume(ctx, id, opts)
      assert_receive {:ab_agent_result, ^id, %{status: :completed, turns: 3}}, 5_000
      assert File.read!(Path.join(tree, "out.txt")) == "seed copied\n"
    end

    refute_received {:chaos_read, _}
  end

  defp read_gate(owner, event) do
    fn
      {:tool_finished, "read_file"} ->
        send(owner, {event, self()})

        receive do
          :release -> :ok
        after
          10_000 -> exit(:gate_timeout)
        end

      _ ->
        :ok
    end
  end

  defp file_script([["user", "copy seed"]], _),
    do: tool("read", "read_file", %{"path" => "in.txt"})

  defp file_script([["user", _], ["assistant", [_]], ["tool_result", "read", text]], _) do
    assert text =~ "UNTRUSTED_DATA"
    assert text =~ "seed"
    tool("write", "write_file", %{"path" => "out.txt", "content" => "seed copied\n"})
  end

  defp file_script(
         [["user", _], _, ["tool_result", "read", _], _, ["tool_result", "write", _]],
         _
       ),
       do: done()

  defp tool(id, name, args) do
    [
      ["tool_use_start", 0, id, name],
      ["tool_input_delta", 0, JSON.encode!(args)],
      ["tool_use_stop", 0],
      ["usage", %{"input_tokens" => 12, "output_tokens" => 3}],
      ["message_stop", "tool_use"]
    ]
  end

  defp done, do: [["text_delta", "Finished."], ["message_stop", "end_turn"]]
  defp runtime(fun), do: [adapter: Script, provider_options: [script: fun]]

  defp start(ctx, opts) do
    defaults = [root: ctx.root, worktree: ctx.worktree, task: "copy seed", notify: self()]
    Agent.start(Keyword.merge(defaults, opts))
  end

  defp resume(ctx, id, opts) do
    Agent.resume(id, Keyword.merge([root: ctx.root, notify: self()], opts))
  end

  defp await(id) do
    assert_receive {:ab_agent_result, ^id, result}, 5_000
    result
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
  end
end
