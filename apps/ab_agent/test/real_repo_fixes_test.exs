defmodule AB.Agent.RealRepoFixesTest do
  use ExUnit.Case, async: false

  alias AB.Agent
  alias AB.Agent.{Gateway, Options, Result}
  alias AB.Observe.Clock
  alias AB.Provider.{Error, Request}

  @moduletag :tmp_dir

  defmodule Fake429Adapter do
    @behaviour AB.Provider

    @impl true
    def turn(_request, opts) do
      agent = Keyword.fetch!(opts, :counter_agent)
      n = Elixir.Agent.get_and_update(agent, fn c -> {c + 1, c + 1} end)
      fail_times = Keyword.get(opts, :fail_times, 2)

      if n <= fail_times do
        {:error,
         %Error{
           type: :rate_limited,
           reason: :http_status,
           status: 429,
           outcome: :not_processed,
           retry_after_ms: 100
         }}
      else
        {:ok, %AB.Provider.Result{content: ["OK"], stop_reason: :end_turn, target: :openrouter}}
      end
    end
  end

  test "AB.Agent.Gateway retries :not_processed HTTP 429 when retry_429? is true (no sleep)", %{
    tmp_dir: _root
  } do
    counter = start_supervised!({Elixir.Agent, fn -> 0 end})
    sleeps = start_supervised!({Elixir.Agent, fn -> [] end}, id: :sleeps)
    clock = Clock.system()
    deadline = Clock.monotonic_time(clock) + 60_000

    req = %Request{
      model: "deepseek/deepseek-v4.1-flash-1017",
      messages: [{:user, "hi"}],
      max_tokens: 64
    }

    opts = [
      timeout_ms: 30_000,
      retry_429?: true,
      retry_sleep: fn ms -> Elixir.Agent.update(sleeps, &[ms | &1]) end,
      gateway_adapter: Fake429Adapter,
      counter_agent: counter,
      fail_times: 2,
      agent_gateway: {:openrouter, clock, deadline, fn _ -> :ok end}
    ]

    assert {:ok, %AB.Provider.Result{content: ["OK"]}} = Gateway.turn(req, opts)
    assert Elixir.Agent.get(counter, & &1) == 3
    assert Elixir.Agent.get(sleeps, & &1) == [100, 100]

    # When retry_429? is false (multi-gateway failover), it returns 429 immediately.
    counter2 = start_supervised!({Elixir.Agent, fn -> 0 end}, id: :c2)

    assert {:error, %Error{status: 429, type: :rate_limited}} =
             Gateway.turn(
               req,
               Keyword.merge(opts, retry_429?: false, counter_agent: counter2, fail_times: 5)
             )

    assert Elixir.Agent.get(counter2, & &1) == 1
  end

  test "AB.Agent runs native read_file, edit_file, search, shell, system_prompt, and safe rejections",
       %{tmp_dir: root} do
    worktree = Path.join(root, "wt")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(worktree)
    File.write!(Path.join(worktree, "hello.txt"), "line1\nneedle\nline3\n")

    test_pid = self()

    script = fn messages, _opts ->
      send(test_pid, {:turn_messages, messages})
      tool_results = for ["tool_result", _, text] <- messages, do: text

      case length(tool_results) do
        0 ->
          {:ok,
           %AB.Provider.Result{
             content: [
               %{"id" => "c1", "tool" => "read_file", "arguments" => %{"path" => "hello.txt"}},
               %{
                 "id" => "c2",
                 "tool" => "read_file",
                 "arguments" => %{"path" => "../escape.txt"}
               }
             ],
             stop_reason: :tool_use,
             usage: %AB.Provider.Usage{input_tokens: 10, output_tokens: 5}
           }}

        2 ->
          [read_res, rej_res] = tool_results
          send(test_pid, {:read_and_rej, read_res, rej_res})
          {:ok, %{"snapshot" => snapshot}} = extract_json(read_res)

          {:ok,
           %AB.Provider.Result{
             content: [
               %{
                 "id" => "c3",
                 "tool" => "edit_file",
                 "arguments" => %{
                   "path" => "hello.txt",
                   "snapshot" => snapshot,
                   "old_string" => "needle",
                   "new_string" => "updated_needle"
                 }
               }
             ],
             stop_reason: :tool_use,
             usage: %AB.Provider.Usage{input_tokens: 10, output_tokens: 5}
           }}

        _ ->
          {:ok,
           %AB.Provider.Result{
             content: ["Done."],
             stop_reason: :end_turn,
             usage: %AB.Provider.Usage{input_tokens: 10, output_tokens: 5}
           }}
      end
    end

    adapter = build_script_adapter(script)

    {:ok, id, _pid} =
      Agent.start(
        root: journal_root,
        worktree: worktree,
        task: "Update needle",
        system_prompt: "Be concise.",
        turn_timeout_ms: 30_000,
        max_output_tokens: 8_192,
        provider: :mock,
        adapter: adapter,
        notify: self()
      )

    assert_receive {:ab_agent_result, ^id, %Result{status: :completed}}, 10_000
    assert_receive {:turn_messages, [["system", "Be concise."], ["user", "Update needle"]]}
    assert_receive {:read_and_rej, read_res, rej_res}
    assert read_res =~ "\"snapshot\":\"sha256:"
    assert rej_res =~ "Tool rejected:"
    assert rej_res =~ "path_outside_scope"
    assert File.read!(Path.join(worktree, "hello.txt")) == "line1\nupdated_needle\nline3\n"
  end

  test "AB.Agent.Options selects OpenRouter when OPENROUTER_API_KEY and OPENROUTER_MODEL are set",
       %{tmp_dir: root} do
    worktree = Path.join(root, "wt_or")
    journal_root = Path.join(root, "j_or")
    File.mkdir_p!(worktree)

    prev =
      for k <-
            ~w(OPENROUTER_API_KEY OPENROUTER_MODEL NUMES_API_KEY NUMES_MODEL CROWLLM_API_KEY CROWLLM_MODEL),
          into: %{},
          do: {k, System.get_env(k)}

    on_exit(fn ->
      for {k, v} <- prev do
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end
    end)

    for k <- Map.keys(prev), do: System.delete_env(k)
    System.put_env("OPENROUTER_API_KEY", "sk-or-test-secret-1234567890")
    System.put_env("OPENROUTER_MODEL", "deepseek/deepseek-v4.1-flash-1017")

    assert "sk-or-test-secret-1234567890" in Options.secrets()
    assert {:ok, session} = Options.prepare(worktree: worktree, task: "hi", provider: :failover)

    assert {:ok, session} =
             Options.with_initial(
               session,
               [worktree: worktree, task: "hi", provider: :failover],
               journal_root
             )

    assert session.initial["failover_models"] == %{
             "openrouter" => "deepseek/deepseek-v4.1-flash-1017"
           }

    assert {:ok, AB.Provider.Failover, prov_opts} =
             Options.provider(session.initial, session.runtime, 30_000, fn _ -> :ok end)

    assert [{Gateway, gw_opts}] = prov_opts[:targets]
    assert gw_opts[:name] == :openrouter
    assert gw_opts[:retry_429?] == true
  end

  defp extract_json(untrusted_text) do
    case Regex.run(~r/(\{.*\})/s, untrusted_text) do
      [_, json] -> JSON.decode(json)
      _ -> :error
    end
  end

  defp build_script_adapter(script) do
    mod = Module.concat(__MODULE__, :"Script#{System.unique_integer([:positive])}")

    defmodule mod do
      @behaviour AB.Provider
      @impl true
      def turn(%Request{messages: messages}, opts) do
        fun = :persistent_term.get({__MODULE__, :script})

        wire =
          Enum.map(messages, fn
            {role, val} -> [Atom.to_string(role), val]
            {:tool_result, id, text} -> ["tool_result", id, text]
          end)

        fun.(wire, opts)
      end
    end

    :persistent_term.put({mod, :script}, script)
    on_exit(fn -> :persistent_term.erase({mod, :script}) end)
    mod
  end
end
