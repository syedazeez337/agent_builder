defmodule AB.Agent.FailoverTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias AB.{Agent, Journal}
  alias AB.HTTPC.TestServer
  alias AB.Journal.{Disk, Run}

  @env ~w(AB_AGENT_HOME OPENROUTER_API_KEY OPENROUTER_MODEL OPENROUTER_ENDPOINT NUMES_API_KEY NUMES_MODEL NUMES_ENDPOINT CROWLLM_API_KEY CROWLLM_MODEL CROWLLM_ENDPOINT)

  setup do
    previous = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    base = Path.join(System.tmp_dir!(), "agent-failover-" <> AB.Data.ID.new!())
    worktree = Path.join(base, "checkout")
    root = Path.join(base, "state")
    File.mkdir_p!(worktree)
    System.put_env("AB_AGENT_HOME", root)

    on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end

      File.rm_rf!(base)
    end)

    %{worktree: worktree, root: root}
  end

  test "the default CLI failover writes a file through CrowLLM after Numes rejects the request",
       ctx do
    owner = self()

    numes =
      start_supervised!(
        {TestServer,
         handler: fn request ->
           send(owner, {:gateway_model, :numes, JSON.decode!(request.body)["model"]})
           {:response, 503, [], ""}
         end}
      )

    crowllm =
      start_supervised!(
        {TestServer,
         handler: fn request ->
           body = JSON.decode!(request.body)
           send(owner, {:gateway_model, :crowllm, body["model"]})

           if Enum.any?(body["messages"], &(&1["role"] == "tool")) do
             stream(%{"content" => "File created."}, "stop")
           else
             stream(
               %{
                 "tool_calls" => [
                   %{
                     "index" => 0,
                     "id" => "write_1",
                     "type" => "function",
                     "function" => %{
                       "name" => "write_file",
                       "arguments" => JSON.encode!(%{"path" => "done.txt", "content" => "done\n"})
                     }
                   }
                 ]
               },
               "tool_calls"
             )
           end
         end}
      )

    System.put_env("NUMES_API_KEY", "numes_fixture_credential")
    System.put_env("NUMES_MODEL", "fixture-numes")
    System.put_env("NUMES_ENDPOINT", TestServer.info(numes).url <> "/api/v1/chat/completions")
    System.put_env("CROWLLM_API_KEY", "crowllm_fixture_credential")
    System.put_env("CROWLLM_MODEL", "fixture-crowllm")
    System.put_env("CROWLLM_ENDPOINT", TestServer.info(crowllm).url <> "/v1/chat/completions")

    output =
      capture_io(fn ->
        Mix.Tasks.Ab.Agent.run(["run", "--worktree", ctx.worktree, "--task", "Create done.txt"])
      end)

    assert_receive {:gateway_model, first, first_model}
    assert {first, first_model} == {:numes, "fixture-numes"}
    for _ <- 1..2, do: assert_receive({:gateway_model, :crowllm, "fixture-crowllm"})
    assert File.read!(Path.join(ctx.worktree, "done.txt")) == "done\n"
    assert output =~ "Gateway numes rejected the request (HTTP 503, server_error)."
    refute output =~ "fixture_credential"
    assert output =~ "Model response received from crowllm."
    assert [_, id] = Regex.run(~r/^Run (\S+)/m, output)
    assert {:ok, %{status: :completed, target: "crowllm", turns: 2}} = Agent.status(id)

    assert capture_io(fn -> Mix.Tasks.Ab.Agent.run(["status", id]) end) =~
             "Last gateway: crowllm."

    run = %Run{id: id, created_at_ms: System.system_time(:millisecond)}

    assert {:ok, {journal, _}} =
             Journal.open(Disk, [root: Path.join(ctx.root, "runs")], run, 5_000)

    assert {:ok, records} = Journal.read(journal, 1, 128, 5_000)

    targets =
      for %{kind: "effect_outcome", payload: %{details: %{"target" => target}}} <- records,
          do: target

    assert targets == ["crowllm", "crowllm"]
    assert {:ok, :closed} = Journal.close(journal, 5_000)
  end

  test "the fallback timeout holds an in-flight request with an unknown outcome", ctx do
    owner = self()
    numes = start_supervised!({TestServer, handler: fn _ -> {:response, 503, [], ""} end})

    crowllm =
      start_supervised!(
        {TestServer,
         handler: fn _ ->
           send(owner, :fallback_received)

           receive do
             :release -> :close_immediately
           after
             5_000 -> :close_immediately
           end
         end}
      )

    System.put_env("NUMES_API_KEY", "numes_fixture_credential")
    System.put_env("NUMES_MODEL", "fixture-numes")
    System.put_env("NUMES_ENDPOINT", TestServer.info(numes).url <> "/api/v1/chat/completions")
    System.put_env("CROWLLM_API_KEY", "crowllm_fixture_credential")
    System.put_env("CROWLLM_MODEL", "fixture-crowllm")
    System.put_env("CROWLLM_ENDPOINT", TestServer.info(crowllm).url <> "/v1/chat/completions")

    assert {:ok, id, _} =
             Agent.start(
               worktree: ctx.worktree,
               task: "Wait",
               provider: :failover,
               provider_options: [target_timeouts: %{crowllm: 250}],
               max_model_retries: 0,
               notify: owner
             )

    assert_receive :fallback_received, 5_000

    assert_receive {:ab_agent_result, ^id, %{status: :unknown, reason: :model_outcome_unknown}},
                   3_000

    assert TestServer.request_count(crowllm) == 1
  end

  test "target defaults are positional and empty endpoint overrides use the presets" do
    System.put_env("NUMES_ENDPOINT", "")
    System.put_env("CROWLLM_ENDPOINT", "")
    alias AB.Agent.Options
    assert {:ok, session} = Options.prepare([])

    snapshot = %{
      "provider" => "failover",
      "failover_models" => %{"numes" => "n", "crowllm" => "c"}
    }

    assert {:ok, AB.Provider.Failover, opts} =
             Options.provider(snapshot, session.runtime, 60_000, fn _ -> :ok end)

    assert [{_, numes}, {_, crowllm}] = opts[:targets]
    assert numes[:timeout_ms] == 60_000
    assert numes[:endpoint] == "https://api.numes.ai/api/v1/chat/completions"
    assert crowllm[:timeout_ms] == 20_000
    assert crowllm[:base_url] == "https://crowllm.com/v1"
    assert is_nil(crowllm[:endpoint])

    only_crowllm = %{snapshot | "failover_models" => %{"crowllm" => "c"}}

    assert {:ok, _, opts} =
             Options.provider(only_crowllm, session.runtime, 30_000, fn _ -> :ok end)

    assert [{_, crowllm}] = opts[:targets]
    assert crowllm[:timeout_ms] == 30_000
  end

  test "warns about a missing setting and runs with the remaining target", ctx do
    numes =
      start_supervised!(
        {TestServer, handler: fn _ -> stream(%{"content" => "Done."}, "stop") end}
      )

    System.put_env("NUMES_API_KEY", "numes_fixture_credential")
    System.put_env("NUMES_MODEL", "fixture-numes")
    System.put_env("NUMES_ENDPOINT", TestServer.info(numes).url <> "/api/v1/chat/completions")
    System.put_env("CROWLLM_MODEL", "fixture-crowllm")

    warning =
      capture_log(fn ->
        assert {:ok, id, _} =
                 Agent.start(
                   worktree: ctx.worktree,
                   task: "Say done.",
                   provider: :failover,
                   notify: self()
                 )

        assert_receive {:ab_agent_result, ^id, %{status: :completed, target: "numes"}}, 5_000
      end)

    assert warning =~ "CROWLLM_API_KEY"
    refute warning =~ "fixture"
    assert TestServer.request_count(numes) == 1
  end

  test "an empty chain returns a synchronous error and warnings name only missing variables",
       ctx do
    System.put_env("NUMES_API_KEY", "do_not_print_fixture_key")
    System.put_env("CROWLLM_MODEL", "do_not_print_fixture_model")

    warning =
      capture_log(fn ->
        assert {:error, :no_failover_targets} =
                 Agent.start(worktree: ctx.worktree, task: "Create done.txt", provider: :failover)
      end)

    assert warning =~ "NUMES_MODEL"
    assert warning =~ "CROWLLM_API_KEY"
    refute warning =~ "do_not_print_fixture"
    refute File.exists?(ctx.root)
  end

  defp stream(delta, stop) do
    body =
      for payload <- [
            %{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => nil}]},
            %{"choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => stop}]}
          ],
          into: "" do
        "data: " <> JSON.encode!(payload) <> "\n\n"
      end

    {:stream, 200, [{"content-type", "text/event-stream"}],
     [{:chunk, body <> "data: [DONE]\n\n"}, :done]}
  end
end
