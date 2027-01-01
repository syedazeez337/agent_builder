defmodule AB.Factory.Phase5AP0Test do
  use ExUnit.Case, async: false

  alias AB.Agent.Options
  alias AB.Factory.{Config, Dispatcher, Gate, Proof}
  alias AB.Workspace.Receipt

  @head String.duplicate("a", 40)

  describe "P0.1 canonical provider/endpoint config contract" do
    test "AB.Agent.Options accepts top-level :endpoint and normalizes it into provider_options" do
      endpoint = "https://openrouter.ai/api/v1/chat/completions"

      assert :ok =
               Options.validate_profile(
                 provider: :openai_compatible,
                 model: "deepseek/deepseek-v4.1-flash",
                 endpoint: endpoint
               )

      assert {:ok, session} =
               Options.prepare(
                 provider: :openai_compatible,
                 model: "deepseek/deepseek-v4.1-flash",
                 endpoint: endpoint
               )

      assert Keyword.get(session.runtime.provider_options, :endpoint) == endpoint
    end

    test "AB.Factory.Config.prepare/2 builds worker and reviewer profiles accepted by AB.Agent.Options" do
      tmp = Path.join(System.tmp_dir!(), "ab_p5a_cfg_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      prev_key = System.get_env("OPENROUTER_API_KEY")
      System.put_env("OPENROUTER_API_KEY", "sk-or-test-key-12345")

      on_exit(fn ->
        if prev_key,
          do: System.put_env("OPENROUTER_API_KEY", prev_key),
          else: System.delete_env("OPENROUTER_API_KEY")
      end)

      forge_name = :"forge_p5a_#{System.unique_integer([:positive])}"

      Application.put_env(:ab_factory, :read_token, "ghp_read_123")
      Application.put_env(:ab_factory, :write_token, "ghp_write_123")

      start_supervised!(
        {AB.Forge.Supervisor,
         name: forge_name,
         base_url: "https://api.github.com",
         read_token_source: {:app_env, :ab_factory, :read_token},
         httpc: AB.Factory.ForgeHTTP}
      )

      endpoint = "https://openrouter.ai/api/v1/chat/completions"

      assert {:ok, ctx} =
               Config.prepare(tmp,
                 repo: "acme/demo",
                 checkout: tmp,
                 remote: "https://github.com/acme/demo.git",
                 check: ["git", "--version"],
                 token_source: {:app_env, :ab_factory, :write_token},
                 forge: forge_name,
                 worker_model: "deepseek/deepseek-v4.1-flash",
                 review_model: "anthropic/claude-sonnet-4",
                 endpoint: endpoint
               )

      assert :ok = Options.validate_profile(ctx.worker)
      assert :ok = Options.validate_profile(ctx.reviewer)

      worktree = Path.join(tmp, "wt")
      File.mkdir_p!(worktree)

      for profile <- [ctx.worker, ctx.reviewer] do
        opts =
          profile ++ [root: Path.join(tmp, "agent"), worktree: worktree, task: "verify config"]

        assert {:ok, session} = Options.prepare(opts)
        assert {:ok, session} = Options.with_initial(session, opts, Path.join(tmp, "agent"))

        assert {:ok, AB.Provider.OpenAICompatible, provider_opts} =
                 Options.provider(session.initial, session.runtime, 5_000, fn _ -> :ok end)

        assert Keyword.get(provider_opts, :endpoint) == endpoint
        assert Keyword.get(provider_opts, :api_key) == "sk-or-test-key-12345"
      end
    end

    test "AB.Factory.Config.prepare/2 rejects invalid agent_profiles upfront" do
      tmp = Path.join(System.tmp_dir!(), "ab_p5a_bad_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      forge_name = :"forge_p5a_bad_#{System.unique_integer([:positive])}"

      Application.put_env(:ab_factory, :read_token, "ghp_read_123")
      Application.put_env(:ab_factory, :write_token, "ghp_write_123")

      start_supervised!(
        {AB.Forge.Supervisor,
         name: forge_name,
         base_url: "https://api.github.com",
         read_token_source: {:app_env, :ab_factory, :read_token},
         httpc: AB.Factory.ForgeHTTP}
      )

      assert {:error, :invalid_factory_configuration} =
               Config.prepare(tmp,
                 repo: "acme/demo",
                 checkout: tmp,
                 remote: "https://github.com/acme/demo.git",
                 check: ["git", "--version"],
                 token_source: {:app_env, :ab_factory, :write_token},
                 forge: forge_name,
                 agent_profiles:
                   {[provider: :openai_compatible, model: "deepseek/v4", unknown_opt: true],
                    [provider: :openai_compatible, model: "anthropic/claude-4"]}
               )
    end
  end

  describe "P0.7 unified Receipt and non-empty Proof enforcement" do
    test "Proof.to_receipt/1 builds a candidate-bound Receipt that passes Gate with require_proof: true" do
      proof =
        Proof.new("issue-1", @head)
        |> Proof.record_exec(["git", "--version"], 0, "git version 2.47.0\n", 12)

      assert {:ok, %Receipt{} = receipt} = Proof.to_receipt(proof)
      assert Receipt.valid_proof?(receipt.proof)

      review = %{"verdict" => "approve", "head" => @head, "policy" => Gate.version()}

      assert {:ok, :ready_to_merge} =
               Gate.evaluate("A", @head, receipt, review, nil, require_proof: true)

      # Journal round-trip preserves proof
      restored = receipt |> Receipt.to_map() |> Receipt.from_map()

      assert {:ok, :ready_to_merge} =
               Gate.evaluate("A", @head, restored, review, nil, require_proof: true)
    end

    test "Gate rejects receipts without proof when require_proof: true" do
      {:ok, bare_receipt} = Receipt.new(@head, ["mix test"], :passed)
      review = %{"verdict" => "approve", "head" => @head, "policy" => Gate.version()}

      assert {:error, :missing_proof} =
               Gate.evaluate("A", @head, bare_receipt, review, nil, require_proof: true)

      assert {:error, :empty_proof} = Proof.to_receipt(Proof.new("issue-empty", @head))
    end
  end

  describe "P0.8 persistent supervised dispatcher" do
    test "start_dispatcher, pause_issue, resume_issue, cancel_issue, and stop_dispatcher work cleanly" do
      tmp = Path.join(System.tmp_dir!(), "ab_p5a_disp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      forge_name = :"forge_p5a_disp_#{System.unique_integer([:positive])}"

      Application.put_env(:ab_factory, :read_token, "ghp_read_123")
      Application.put_env(:ab_factory, :write_token, "ghp_write_123")

      start_supervised!(
        {AB.Forge.Supervisor,
         name: forge_name,
         base_url: "https://api.github.com",
         read_token_source: {:app_env, :ab_factory, :read_token},
         httpc: AB.Factory.ForgeHTTP}
      )

      {:ok, issue_id} =
        AB.Factory.add(tmp, %{
          "title" => "Persistent dispatcher test issue",
          "body" => "Verify dispatcher pause, resume, and cancel controls",
          "repo" => "acme/demo",
          "base" => "main",
          "tier" => "B"
        })

      {:ok, pid} =
        AB.Factory.start_dispatcher(tmp,
          repo: "acme/demo",
          checkout: tmp,
          remote: "https://github.com/acme/demo.git",
          check: ["git", "--version"],
          token_source: {fn -> {:ok, "ghp_write"} end},
          forge: forge_name,
          poll_ms: :manual,
          agent_profiles:
            {[provider: :mock, model: "deepseek/v4"],
             [provider: :mock, model: "anthropic/claude-4"]}
        )

      assert Process.alive?(pid)
      assert Dispatcher.whereis(tmp) == pid

      assert :ok = AB.Factory.pause_issue(tmp, issue_id)
      assert {:ok, status} = AB.Factory.dispatcher_status(tmp)
      assert issue_id in status.paused

      assert :ok = AB.Factory.resume_issue(tmp, issue_id)
      assert {:ok, status2} = AB.Factory.dispatcher_status(tmp)
      refute issue_id in status2.paused

      assert {:ok, cancelled} = AB.Factory.cancel_issue(tmp, issue_id)
      assert cancelled.phase == :failed
      assert cancelled.reason == "operator_cancelled"

      assert :ok = AB.Factory.stop_dispatcher(tmp)
      assert Dispatcher.whereis(tmp) == nil
    end
  end
end
