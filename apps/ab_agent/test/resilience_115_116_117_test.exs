defmodule AB.Agent.Resilience115116117Test do
  use ExUnit.Case, async: false

  alias AB.Agent
  alias AB.Agent.{CLI, Gateway, Options, Result}
  alias AB.Observe.Clock
  alias AB.Observe.Clock.Test, as: TestClock
  alias AB.Provider.{Error, Request, Usage}

  defmodule ScriptedAdapter do
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      agent = Keyword.fetch!(opts, :script)
      step = Elixir.Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      step.(request, opts)
    end
  end

  defmodule GatewayScriptedAdapter do
    @behaviour AB.Provider

    @impl true
    def turn(_request, opts) do
      agent = Keyword.fetch!(opts, :script)
      Elixir.Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
    end
  end

  defp tmp_dirs do
    base =
      Path.join(
        System.tmp_dir!(),
        "ab_agent_resilience_#{System.unique_integer([:positive, :monotonic])}"
      )

    wt = Path.join(base, "worktree")
    root = Path.join(base, "journal")
    File.mkdir_p!(wt)
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)
    {wt, root, base}
  end

  test "#115: recovers from stop_reason == :max_tokens and strips partial tool calls" do
    {wt, root, _base} = tmp_dirs()

    script =
      start_supervised!({Elixir.Agent,
       fn ->
         [
           fn _req, _opts ->
             {:ok,
              %{
                content: [
                  %{"reasoning" => "Long chain of thought..."},
                  "Partial answer",
                  %{
                    "id" => "partial_call",
                    "tool" => "list_files",
                    "arguments" => %{"path" => "."}
                  }
                ],
                stop_reason: :max_tokens,
                target: nil,
                usage: %Usage{input_tokens: 100, output_tokens: 16_384}
              }}
           end,
           fn req, _opts ->
             # Partial tool call must NOT be left in history without a tool_result.
             refute Enum.any?(req.messages, fn
                      {:assistant, items} when is_list(items) ->
                        Enum.any?(items, &(is_map(&1) and Map.has_key?(&1, "tool")))

                      _ ->
                        false
                    end)

             assert Enum.any?(req.messages, fn
                      {:user, text} when is_binary(text) -> text =~ "output token limit"
                      _ -> false
                    end)

             {:ok,
              %{
                content: ["Concise final answer."],
                stop_reason: :end_turn,
                target: nil,
                usage: %Usage{input_tokens: 200, output_tokens: 20}
              }}
           end
         ]
       end})

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Solve concisely",
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 10_000
  end

  test "#115: enforces incomplete_turn retry cap after 2 consecutive max_tokens responses" do
    {wt, root, _base} = tmp_dirs()

    max_tokens_resp = fn _req, _opts ->
      {:ok,
       %{
         content: [%{"reasoning" => "Still thinking..."}],
         stop_reason: :max_tokens,
         target: nil,
         usage: %Usage{input_tokens: 50, output_tokens: 1_000}
       }}
    end

    script =
      start_supervised!(
        {Elixir.Agent, fn -> [max_tokens_resp, max_tokens_resp, max_tokens_resp] end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Loop forever",
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id,
                    %Result{status: :failed, reason: :incomplete_turn, turns: 3}},
                   10_000
  end

  test "#115: accepts valid tool calls returned with stop_reason == :end_turn" do
    {wt, root, _base} = tmp_dirs()
    File.write!(Path.join(wt, "hello.txt"), "hi\n")

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn _req, _opts ->
               {:ok,
                %{
                  content: [
                    %{
                      "id" => "c1",
                      "tool" => "read_file",
                      "arguments" => %{"path" => "hello.txt"}
                    }
                  ],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 50, output_tokens: 20}
                }}
             end,
             fn req, _opts ->
               assert Enum.any?(req.messages, fn
                        {:tool_result, "c1", text} -> text =~ "hi"
                        _ -> false
                      end)

               {:ok,
                %{
                  content: ["Read hello.txt."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 80, output_tokens: 10}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Read hello.txt",
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 10_000
  end

  test "#115: scales per-response context guard for large reasoning_content responses" do
    {wt, root, _base} = tmp_dirs()
    # ~40,000 estimated tokens (160 KiB) exceeds the old 32,768 hard limit,
    # but fits within scaled headroom for max_output_tokens: 65_536.
    big_reasoning = String.duplicate("thought ", 20_000)

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn req, _opts ->
               assert req.max_tokens == 65_536

               {:ok,
                %{
                  content: [%{"reasoning" => big_reasoning}, "Final answer."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 100, output_tokens: 40_000}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Deep reason",
               provider: :openai_compatible,
               model: "test-model",
               max_output_tokens: 65_536,
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 1}}, 10_000
  end

  test "#115/#116: Options validates and forwards chunk_timeout_ms, max_retries, and max_output_tokens" do
    {wt, root, _base} = tmp_dirs()
    assert {:ok, session} = Options.prepare([])

    assert {:ok, prepared} =
             Options.with_initial(
               session,
               [
                 worktree: wt,
                 task: "Check opts",
                 provider: :openai_compatible,
                 model: "m",
                 max_output_tokens: 48_000,
                 chunk_timeout_ms: 180_000,
                 max_retries: 4
               ],
               root
             )

    assert prepared.initial["limits"]["max_output_tokens"] == 48_000
    assert prepared.initial["limits"]["chunk_timeout_ms"] == 180_000
    assert prepared.initial["limits"]["max_retries"] == 4

    assert {:ok, AB.Provider.OpenAICompatible, provider_opts} =
             Options.provider(
               prepared.initial,
               prepared.runtime,
               60_000,
               fn _ -> :ok end,
               "run_1"
             )

    assert provider_opts[:chunk_timeout_ms] == 180_000
    assert provider_opts[:max_retries] == 4

    # max_retries: 0 is valid; out-of-range values are rejected.
    assert {:ok, _} =
             Options.with_initial(
               session,
               [worktree: wt, task: "Zero retries", provider: :mock, max_retries: 0],
               root
             )

    assert {:error, {:invalid_budget, :max_retries}} =
             Options.with_initial(
               session,
               [worktree: wt, task: "Bad retries", provider: :mock, max_retries: 6],
               root
             )

    assert {:error, {:invalid_budget, :chunk_timeout_ms}} =
             Options.with_initial(
               session,
               [worktree: wt, task: "Bad chunk", provider: :mock, chunk_timeout_ms: 0],
               root
             )
  end

  test "#116: Gateway retries :not_processed transient errors with TestClock and never retries :unknown" do
    clock_pid = start_supervised!(TestClock)
    clock = TestClock.clock(clock_pid)
    tasks = start_supervised!(Task.Supervisor)
    deadline = Clock.monotonic_time(clock) + 60_000
    owner = self()

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             {:error,
              %Error{
                type: :overloaded,
                reason: :http_status,
                status: 529,
                outcome: :not_processed
              }},
             {:error,
              %Error{
                type: :server_error,
                reason: :http_status,
                status: 503,
                outcome: :not_processed
              }},
             {:ok,
              %AB.Provider.Result{content: ["Recovered."], stop_reason: :end_turn, usage: nil}}
           ]
         end}
      )

    req = %Request{model: "m", messages: [{:user, "hi"}], max_tokens: 32, tools: []}

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        Gateway.turn(req,
          agent_gateway: {:numes, clock, deadline, &send(owner, &1)},
          retry_429?: true,
          gateway_max_retries: 3,
          gateway_adapter: GatewayScriptedAdapter,
          script: script,
          timeout_ms: 30_000
        )
      end)

    assert :ok = TestClock.await_pending(clock_pid, 1)
    assert_received {:gateway_rejected, :numes, 529, :overloaded}
    assert :ok = TestClock.advance(clock_pid, 1_000)

    assert :ok = TestClock.await_pending(clock_pid, 1)
    assert_received {:gateway_rejected, :numes, 503, :server_error}
    assert :ok = TestClock.advance(clock_pid, 2_000)

    assert {:ok, %AB.Provider.Result{content: ["Recovered."]}} = Task.await(task, 2_000)

    # Ambiguous :unknown outcome must NEVER be retried.
    unknown_script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             {:error,
              %Error{type: :timeout_unknown_outcome, reason: :request_timeout, outcome: :unknown}}
           ]
         end},
        id: :unknown_script
      )

    assert {:error, %Error{type: :timeout_unknown_outcome, outcome: :unknown}} =
             Gateway.turn(req,
               agent_gateway: {:numes, clock, deadline, fn _ -> :ok end},
               retry_429?: true,
               gateway_max_retries: 3,
               gateway_adapter: GatewayScriptedAdapter,
               script: unknown_script,
               timeout_ms: 30_000
             )
  end

  test "#117: agent recovers from per-command shell timeout instead of halting with :tool_outcome_unknown" do
    {wt, root, _base} = tmp_dirs()

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn _req, _opts ->
               {:ok,
                %{
                  content: [
                    %{
                      "id" => "sh1",
                      "tool" => "shell",
                      "arguments" => %{
                        "command" => "erl",
                        "args" => [
                          "-noshell",
                          "-eval",
                          ~S|io:put_chars("partial-line\n"), timer:sleep(60000).|
                        ],
                        "cwd" => ".",
                        "timeout_ms" => 1_500
                      }
                    }
                  ],
                  stop_reason: :tool_use,
                  target: nil,
                  usage: %Usage{input_tokens: 50, output_tokens: 20}
                }}
             end,
             fn req, _opts ->
               tool_msg =
                 Enum.find_value(req.messages, fn
                   {:tool_result, "sh1", text} -> text
                   _ -> nil
                 end)

               assert tool_msg =~ "Command timed out after 1500ms"
               assert tool_msg =~ "partial-line"

               {:ok,
                %{
                  content: ["Adjusted after timeout."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 90, output_tokens: 15}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Run command",
               mode: :native,
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 15_000
  end

  test "#115/#116/#117: CLI.run_json accepts max_output_tokens, chunk_timeout_ms, and max_retries" do
    {wt, root, base} = tmp_dirs()
    cfg_path = Path.join(base, "cfg.json")
    out_path = Path.join(base, "out.json")

    File.write!(
      cfg_path,
      JSON.encode!(%{
        "worktree" => wt,
        "root" => root,
        "task" => "Say hi",
        "provider" => "mock",
        "mode" => "native",
        "output_path" => out_path,
        "max_output_tokens" => 40_000,
        "chunk_timeout_ms" => 150_000,
        "max_retries" => 3
      })
    )

    assert :ok = CLI.run_json(cfg_path)
    out = out_path |> File.read!() |> JSON.decode!()
    assert out["status"] == "completed"
  end

  test "#117: FreehandExec (bash) per-command timeout recovers instead of halting with :tool_outcome_unknown" do
    {wt, root, _base} = tmp_dirs()

    sleep_cmd =
      case :os.type() do
        {:win32, _} -> "Write-Output 'freehand-partial'; Start-Sleep -Seconds 30"
        _ -> "echo 'freehand-partial'; sleep 30"
      end

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn _req, _opts ->
               {:ok,
                %{
                  content: [
                    %{
                      "id" => "b1",
                      "tool" => "bash",
                      "arguments" => %{"command" => sleep_cmd, "timeout_s" => 2}
                    }
                  ],
                  stop_reason: :tool_use,
                  target: nil,
                  usage: %Usage{input_tokens: 50, output_tokens: 20}
                }}
             end,
             fn req, _opts ->
               tool_msg =
                 Enum.find_value(req.messages, fn
                   {:tool_result, "b1", text} -> text
                   _ -> nil
                 end)

               assert tool_msg =~ "Command timed out after 2000ms"

               {:ok,
                %{
                  content: ["Recovered from bash timeout."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 90, output_tokens: 15}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Run slow bash command",
               mode: :freehand,
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed, turns: 2}}, 20_000
  end

  test "#117: DockerNative.Shell exposes then chain schema and returns clean error when disabled" do
    schema = AB.Agent.Tools.DockerNative.Shell.input_schema()
    assert Map.has_key?(schema["properties"], "then")
    assert schema["properties"]["then"]["maxItems"] == 7

    prev = System.get_env("AB_DOCKER_CONTAINER")
    System.delete_env("AB_DOCKER_CONTAINER")

    on_exit(fn ->
      if prev, do: System.put_env("AB_DOCKER_CONTAINER", prev)
    end)

    {wt, _root, _base} = tmp_dirs()

    {:ok, role} =
      AB.Tools.Policy.role(:worker,
        allowed_tools: ["shell"],
        allowed_effects: [:shell],
        path_scopes: [wt]
      )

    {:ok, actor} = AB.Tools.Policy.new_actor("docker-test", role)
    {:ok, ctx} = AB.Tools.Context.new(run_id: AB.Data.ID.new!("run"), actor: actor, worktree: wt)
    deadline = Clock.monotonic_time(ctx.clock) + 10_000

    assert {:error, :no_docker_container} =
             AB.Agent.Tools.DockerNative.Shell.call(
               %{
                 "command" => "echo",
                 "args" => ["hi"],
                 "cwd" => ".",
                 "then" => [%{"command" => "echo", "args" => ["step2"]}]
               },
               ctx,
               deadline
             )
  end
end
