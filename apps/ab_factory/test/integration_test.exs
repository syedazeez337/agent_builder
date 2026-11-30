defmodule AB.Factory.IntegrationTest do
  use ExUnit.Case

  alias AB.Factory
  alias AB.Forge.Test.FakeGitHub
  alias AB.Observe.Fault

  @moduletag :factory_native
  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "abf-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{tmp_dir: root}
  end

  @moduletag timeout: 480_000
  @slug "acme/factory"
  @forge AB.Factory.TestForge

  defmodule Script do
    @moduledoc false
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      history =
        Enum.map(request.messages, fn
          {role, text} -> [Atom.to_string(role), text]
          {:tool_result, id, text} -> ["tool_result", id, text]
        end)

      events =
        case List.last(history) do
          ["tool_result", "write", _] ->
            [["text_delta", "Finished."], ["message_stop", "end_turn"]]

          ["user", prompt] ->
            send(opts[:observer], {:model_started, request.model})
            {path, content} = response(request.model, prompt, opts[:scenario], opts[:marker])

            [
              ["tool_use_start", 0, "write", "write_file"],
              ["tool_input_delta", 0, JSON.encode!(%{"path" => path, "content" => content})],
              ["tool_use_stop", 0],
              ["message_stop", "tool_use"]
            ]
        end

      fixture = %{"version" => 1, "turns" => [%{"messages" => history, "events" => events}]}
      {:ok, mock} = AB.Provider.Mock.decode(JSON.encode!(fixture))
      AB.Provider.Mock.turn(request, script: mock)
    end

    defp response("worker-model", prompt, _, marker) do
      content = if String.contains?(prompt, "Revise marker."), do: "Updated\n", else: "Initial\n"
      {"factory-marker.txt", marker || content}
    end

    defp response("reviewer-model", prompt, scenario, _) do
      unless String.contains?(prompt, "factory-marker.txt"), do: raise("missing candidate diff")

      verdict =
        if scenario == :reject or
             (scenario == :revise and not String.contains?(prompt, "+Updated")) do
          %{"verdict" => "request_changes", "findings" => ["Revise marker."]}
        else
          %{"verdict" => "approve", "findings" => []}
        end

      {"verdict.json", JSON.encode!(verdict)}
    end
  end

  @tag tier: "A"
  @tag check: ["git", "diff", "--output=check-output", "HEAD", "--"]
  test "a native worker and reviewer produce a verified, conditionally merged PR", ctx do
    {fixture, id} = fixture(ctx)

    assert {:ok, [%{id: ^id, phase: :merged, head: head, pr: 1}]} =
             Factory.run(fixture.root, fixture.opts)

    assert git!(fixture.remote, ["rev-parse", "refs/heads/main"]) == head
    assert merge_requests(fixture.server) == [%{"sha" => head}]
    assert model_starts() == %{"worker-model" => 1, "reviewer-model" => 1}
    assert {:ok, []} = Factory.run(fixture.root, fixture.opts)
    assert_verification_removed(fixture, 1)
  end

  @tag skip: match?({:win32, _}, :os.type())
  test "recovers and merges from a factory root reached through a filesystem alias", ctx do
    target = Path.join(ctx.tmp_dir, "physical")
    aliased = Path.join(ctx.tmp_dir, "alias")
    File.mkdir!(target)
    File.ln_s!(target, aliased)
    {fixture, id} = fixture(%{ctx | tmp_dir: aliased})

    crash =
      Fault.crash_at([:factory, :after_external], :kill,
        scope: :global,
        times: 1,
        when: &(&1.step == :worktree)
      )

    on_exit(fn -> Fault.clear(crash) end)

    assert {:ok, [%{id: ^id, phase: :merged, head: head, pr: 1}]} =
             Factory.run(fixture.root, fixture.opts)

    assert Fault.hits(crash) == 1
    assert merge_requests(fixture.server) == [%{"sha" => head}]
    assert_verification_removed(fixture, 1)
  end

  @tag tier: "C"
  test "tier C stays local until an explicit decision, and rejection is terminal", ctx do
    {fixture, id} = fixture(ctx)
    denied = seed_issue(fixture, "C")

    assert {:ok, issues} = Factory.run(fixture.root, fixture.opts)
    assert Enum.map(issues, & &1.phase) == [:held_for_owner, :held_for_owner]
    assert FakeGitHub.requests(fixture.server) == []
    assert {:ok, %{phase: :approved}} = Factory.decide(fixture.root, id, :approve)

    assert {:ok, %{phase: :failed, reason: "owner_rejected"}} =
             Factory.decide(fixture.root, denied, :reject)

    assert {:ok, [%{id: ^id, phase: :merged}]} = Factory.run(fixture.root, fixture.opts)
  end

  @tag scenario: :revise
  test "review requests one revision and the new candidate receives fresh evidence", ctx do
    {fixture, id} = fixture(ctx)

    cleanup_crash =
      Fault.crash_at([:workspace, :before_git], :kill,
        scope: :global,
        times: 1,
        when: &(&1.operation == :worktree_remove)
      )

    on_exit(fn -> Fault.clear(cleanup_crash) end)

    assert {:ok, [%{id: ^id, phase: :merged, round: 1, head: head}]} =
             Factory.run(fixture.root, fixture.opts)

    assert Fault.hits(cleanup_crash) == 1
    assert git!(fixture.remote, ["show", "#{head}:factory-marker.txt"]) == "Updated"
    assert model_starts() == %{"worker-model" => 2, "reviewer-model" => 2}
    assert_verification_removed(fixture, 1)
  end

  @tag scenario: :reject
  test "the second change request exhausts the revision allowance", ctx do
    {fixture, id} = fixture(ctx)

    assert {:ok, [%{id: ^id, phase: :failed, reason: "review_round_limit", round: 1}]} =
             Factory.run(fixture.root, fixture.opts)

    assert FakeGitHub.requests(fixture.server) == []
  end

  @tag move_head: true
  test "the writer refuses a head moved after creation", ctx do
    {fixture, id} = fixture(ctx)

    assert {:ok, [%{id: ^id, phase: :failed, reason: "head_mismatch", head: head}]} =
             Factory.run(fixture.root, fixture.opts)

    assert merge_requests(fixture.server) == [%{"sha" => head}]
  end

  @tag check: ["git", "rev-parse", "--verify", "does-not-exist"]
  test "a failed check never reaches review or forge", ctx do
    {fixture, id} = fixture(ctx)

    assert {:ok, [%{id: ^id, phase: :failed, reason: "command_exit_128"}]} =
             Factory.run(fixture.root, fixture.opts)

    assert model_starts() == %{"worker-model" => 1}
    assert FakeGitHub.requests(fixture.server) == []
    assert_verification_removed(fixture, 1)
  end

  @tag check: [
         "git",
         "-c",
         "user.name=Check",
         "-c",
         "user.email=check@example.com",
         "commit",
         "--allow-empty",
         "-m",
         "check moved head"
       ]
  test "a check that moves HEAD fails verification and removes the worktree", ctx do
    {fixture, id} = fixture(ctx)

    assert {:ok, [%{id: ^id, phase: :failed, reason: "verification_tree_changed"}]} =
             Factory.run(fixture.root, fixture.opts)

    assert model_starts() == %{"worker-model" => 1}
    assert FakeGitHub.requests(fixture.server) == []
    assert_verification_removed(fixture, 1)
  end

  for step <- [
        :worktree,
        :worker,
        :candidate,
        :verify,
        :review,
        :reserve,
        :publish,
        :open_pr,
        :merge
      ],
      checkpoint <- [:after_intent, :after_external, :before_sync] do
    @tag step: step, checkpoint: checkpoint
    test "recovers when #{step} is killed at #{checkpoint}", ctx do
      {fixture, id} = fixture(ctx)
      {step, checkpoint} = {ctx.step, ctx.checkpoint}

      observe = fn %{step: stage} ->
        send(fixture.observer, {:intent, stage})
        :ok
      end

      intents = Fault.inject([:factory, :after_intent], {:apply, observe}, scope: :global)

      kill =
        Fault.crash_at([:factory, checkpoint], :kill,
          scope: :global,
          times: 1,
          when: &(&1.step == step)
        )

      on_exit(fn -> Enum.each([intents, kill], &Fault.clear/1) end)

      assert {:ok, [%{id: ^id} = result]} = Factory.run(fixture.root, fixture.opts)

      assert Fault.hits(kill) == 1,
             "expected #{step} to reach #{checkpoint}, got #{inspect(result)}"

      assert Fault.clear(kill) == :ok
      assert {:ok, ^result} = Factory.status(fixture.root, id)
      assert {:ok, []} = Factory.run(fixture.root, fixture.opts)
      if step == :verify, do: assert_verification_removed(fixture, 1)

      case {step, checkpoint} do
        {_, :after_intent} ->
          assert %{phase: :failed, reason: "unknown_effect"} = result

        {:verify, :after_external} ->
          assert %{phase: :failed, reason: "unknown_effect"} = result

        {:verify, :before_sync} ->
          assert result.phase == :merged or result.reason == "unknown_effect"

        _ ->
          assert %{phase: :merged} = result
      end

      attempts = drain(:intent)
      # The killing rule has priority at the first checkpoint. All other
      # steps can only record one intent, including after recovery.
      assert length(attempts) == length(Enum.uniq(attempts))
      assert Enum.all?(Map.values(model_starts()), &(&1 == 1))

      writes = Enum.filter(FakeGitHub.requests(fixture.server), &(&1.method in ["POST", "PUT"]))
      assert length(writes) == length(Enum.uniq_by(writes, & &1.method))
      if result.phase == :merged, do: assert(length(writes) == 2)

      if checkpoint == :after_intent and step == :merge,
        do: assert(merge_requests(fixture.server) == [])
    end
  end

  test "a killed issue state machine can resume its in-flight worktree from the ledger", ctx do
    {fixture, id} = fixture(ctx)
    observer = self()

    pause = fn _ ->
      send(observer, :worktree_exists)

      receive do
        :release -> :ok
      after
        10_000 -> exit(:checkpoint_timeout)
      end
    end

    point =
      Fault.inject([:factory, :after_external], {:apply, pause},
        scope: :global,
        times: 1,
        when: &(&1.step == :worktree)
      )

    on_exit(fn -> Fault.clear(point) end)

    task =
      Task.Supervisor.async_nolink(AB.Factory.Tasks, fn ->
        Factory.run(fixture.root, fixture.opts)
      end)

    assert_receive :worktree_exists, 120_000

    {:ok, root} = AB.Factory.Config.normalize(fixture.root)
    [{pid, _}] = Registry.lookup(AB.Factory.Registry, AB.Factory.Ledger.key(root, id))
    Process.exit(pid, :kill)
    assert {:ok, [%{error: %{reason: :issue_interrupted}}]} = Task.await(task, 10_000)
    assert {:ok, [%{id: ^id, phase: :merged}]} = Factory.run(fixture.root, fixture.opts)
    assert model_starts() == %{"worker-model" => 1, "reviewer-model" => 1}
  end

  @tag :live
  test "merges a marker into the explicitly configured scratch GitHub repository", ctx do
    repo = System.get_env("AB_FACTORY_TEST_REPO")
    read = System.get_env("AB_FORGE_READ_TOKEN")
    write = System.get_env("AB_FORGE_WRITE_TOKEN")

    if Enum.all?([repo, read, write], &(is_binary(&1) and &1 != "")) do
      System.delete_env("AB_FORGE_READ_TOKEN")
      System.delete_env("AB_FORGE_WRITE_TOKEN")

      on_exit(fn ->
        System.put_env("AB_FORGE_READ_TOKEN", read)
        System.put_env("AB_FORGE_WRITE_TOKEN", write)
      end)

      remote = System.get_env("AB_FACTORY_TEST_REMOTE") || "https://github.com/#{repo}.git"
      checkout = Path.join(ctx.tmp_dir, "checkout")
      root = Path.join(ctx.tmp_dir, "factory")

      opts =
        stack_opts(
          repo,
          checkout,
          remote,
          "https://api.github.com",
          read,
          write,
          Map.put(ctx, :marker, AB.Data.ID.new!())
        )

      assert {:ok, _} =
               AB.Factory.Remote.read(
                 %{remote: remote, checkout: ctx.tmp_dir, client: %{name: @forge}},
                 ["clone", "--", remote, checkout]
               )

      base = git!(checkout, ["branch", "--show-current"])
      {:ok, id} = Factory.add(root, issue(repo, base, "A"))
      assert {:ok, [%{id: ^id, phase: :merged}]} = Factory.run(root, opts)
    else
      IO.puts("Live factory exercise requires AB_FACTORY_TEST_REPO and both forge tokens.")
    end
  end

  defp fixture(ctx) do
    checkout = Path.join(ctx.tmp_dir, "checkout")
    remote = Path.join(ctx.tmp_dir, "remote.git")
    root = Path.join(ctx.tmp_dir, "factory")
    File.mkdir_p!(checkout)
    git!(checkout, ["init", "--initial-branch=main"])
    git!(checkout, ["init", "--bare", "--initial-branch=main", remote])
    File.write!(Path.join(checkout, "README.md"), "Scratch\n")
    File.write!(Path.join(checkout, ".gitignore"), "check-output\n")
    git!(checkout, ["add", "README.md", ".gitignore"])

    git!(checkout, [
      "-c",
      "user.name=Factory",
      "-c",
      "user.email=factory@example.invalid",
      "commit",
      "--no-gpg-sign",
      "-m",
      "seed"
    ])

    git!(checkout, ["push", "--", remote, "HEAD:refs/heads/main"])

    state = start_supervised!({Agent, fn -> nil end})
    handler = fn req -> reply(req, state, remote, Map.get(ctx, :move_head, false)) end
    server = start_supervised!({FakeGitHub, handler: handler})

    opts =
      stack_opts(
        @slug,
        checkout,
        remote,
        FakeGitHub.base_url(server),
        "fixture-read",
        "fixture-write",
        ctx
      )

    fixture = %{
      root: root,
      checkout: checkout,
      remote: remote,
      opts: opts,
      server: server,
      observer: self()
    }

    {fixture, seed_issue(fixture, Map.get(ctx, :tier, "A"))}
  end

  defp seed_issue(fixture, tier) do
    {:ok, id} = Factory.add(fixture.root, issue(@slug, "main", tier))

    id
  end

  defp issue(repo, base, tier) do
    %{
      "title" => "Add a factory marker",
      "body" => "Create factory-marker.txt with the word Initial.",
      "repo" => repo,
      "base" => base,
      "tier" => tier
    }
  end

  defp stack_opts(repo, checkout, remote, url, read, write, ctx) do
    Application.put_env(:ab_factory, :read_token, read)
    Application.put_env(:ab_factory, :write_token, write)

    on_exit(fn ->
      Application.delete_env(:ab_factory, :read_token)
      Application.delete_env(:ab_factory, :write_token)
    end)

    start_supervised!(
      {AB.Forge.Supervisor,
       name: @forge,
       httpc: AB.Factory.ForgeHTTP,
       base_url: url,
       read_token_source: {:app_env, :ab_factory, :read_token}}
    )

    runtime = [
      adapter: Script,
      provider: :mock,
      provider_options: [
        observer: self(),
        scenario: Map.get(ctx, :scenario),
        marker: Map.get(ctx, :marker)
      ]
    ]

    [
      repo: repo,
      checkout: checkout,
      remote: remote,
      forge: @forge,
      check: Map.get(ctx, :check, ["git", "rev-parse", "--verify", "HEAD"]),
      token_source: {:app_env, :ab_factory, :write_token},
      agent_profiles: {[model: "worker-model"] ++ runtime, [model: "reviewer-model"] ++ runtime}
    ]
  end

  defp reply(%{method: "POST", path: "/repos/acme/factory/pulls", json: data}, state, remote, _) do
    pr = %{
      "number" => 1,
      "state" => "open",
      "merged" => false,
      "body" => data["body"],
      "head" => %{
        "sha" => git!(remote, ["rev-parse", "refs/heads/" <> data["head"]]),
        "ref" => data["head"]
      },
      "base" => %{"ref" => data["base"]}
    }

    Agent.update(state, fn nil -> pr end, 5_000)
    {201, [], pr}
  end

  defp reply(%{method: "GET", path: "/repos/acme/factory/pulls"}, state, _, _) do
    prs = Agent.get(state, fn pr -> if pr, do: [pr], else: [] end, 5_000)
    {200, [], prs}
  end

  defp reply(%{method: "GET", path: "/repos/acme/factory/pulls/1"}, state, _, _) do
    {200, [], Agent.get(state, & &1, 5_000)}
  end

  defp reply(
         %{method: "PUT", path: "/repos/acme/factory/pulls/1/merge", json: %{"sha" => expected}},
         state,
         remote,
         moved?
       ) do
    pr = Agent.get(state, & &1, 5_000)

    if not moved? and pr["head"]["sha"] == expected do
      git!(remote, ["update-ref", "refs/heads/" <> pr["base"]["ref"], expected])
      Agent.update(state, &Map.merge(&1, %{"state" => "closed", "merged" => true}), 5_000)
      {200, [], %{"merged" => true, "sha" => expected, "message" => "Merged"}}
    else
      {409, [], %{"message" => "Head moved"}}
    end
  end

  defp reply(_, _, _, _), do: {404, [], %{"message" => "Not found"}}

  defp merge_requests(server),
    do: for(req <- FakeGitHub.requests(server), req.method == "PUT", do: req.json)

  defp model_starts, do: :model_started |> drain() |> Enum.frequencies()

  defp drain(tag, acc \\ []) do
    receive do
      {^tag, value} -> drain(tag, [value | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp git!(dir, args) do
    assert {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp assert_verification_removed(fixture, worker_count) do
    workspace = Path.join(fixture.root, "workspace")

    # Globs interpret backslashes in the Windows temp path as escapes.
    entries = File.ls!(workspace)
    assert Enum.count(entries, &String.starts_with?(&1, "w-")) == worker_count

    registered = git!(fixture.checkout, ["worktree", "list", "--porcelain"])
    assert length(Regex.scan(~r/^worktree /m, registered)) == worker_count + 1
  end
end
