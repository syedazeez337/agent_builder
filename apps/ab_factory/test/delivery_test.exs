defmodule AB.Factory.DeliveryTest do
  use ExUnit.Case

  alias AB.Factory.{Delivery, EffectJournal, Ledger}
  alias AB.Forge.Test.FakeGitHub
  alias AB.Journal
  alias AB.Observe.Fault

  @moduletag :tmp_dir
  @head String.duplicate("a", 40)
  @forge AB.Factory.DeliveryForge

  test "reconciles PR creation by marker and recovers its number without sending another POST",
       %{tmp_dir: root} do
    state = start_supervised!({Agent, fn -> %{pr: nil, lists: 0} end})

    handler = fn
      %{method: "POST", json: row} ->
        pr = %{
          "number" => 1,
          "state" => "open",
          "merged" => false,
          "head" => %{"sha" => @head, "ref" => row["head"]},
          "base" => %{"ref" => row["base"]},
          "body" => row["body"]
        }

        Agent.update(state, fn %{pr: nil} = current -> %{current | pr: pr} end, 2_000)
        {201, [], pr}

      %{method: "GET", path: "/repos/owner/repo/pulls"} ->
        {count, pr} =
          Agent.get_and_update(
            state,
            fn current ->
              {{current.lists, current.pr}, %{current | lists: current.lists + 1}}
            end,
            2_000
          )

        if count == 1 do
          {429, [{"retry-after", "0"}], %{"message" => "Try again"}}
        else
          {200, [], [pr]}
        end

      %{method: "GET", path: "/repos/owner/repo/pulls/1"} ->
        {200, [], Agent.get(state, & &1.pr, 2_000)}
    end

    server = start_supervised!({FakeGitHub, handler: handler})
    Application.put_env(:ab_factory, :read_token, "fixture-read")
    Application.put_env(:ab_factory, :write_token, "fixture-write")

    on_exit(fn ->
      Application.delete_env(:ab_factory, :read_token)
      Application.delete_env(:ab_factory, :write_token)
    end)

    start_supervised!(
      {AB.Forge.Supervisor,
       name: @forge,
       httpc: AB.Factory.ForgeHTTP,
       base_url: FakeGitHub.base_url(server),
       user_agent: "factory-recovery-test/1.0",
       api_version: "2022-11-28",
       read_token_source: {:app_env, :ab_factory, :read_token}}
    )

    {:ok, client} = AB.Forge.Supervisor.fetch_config(@forge)

    ctx = %{
      repo: "owner/repo",
      client: Map.delete(client, :read_token),
      token_source: {:app_env, :ab_factory, :write_token}
    }

    issue_fields = %{
      "title" => "Marker",
      "body" => "Add a file.",
      "repo" => "owner/repo",
      "base" => "main",
      "tier" => "A"
    }

    {:ok, id} = AB.Factory.add(root, issue_fields)

    ref =
      Fault.crash_at([:factory, :after_external], :kill,
        scope: :global,
        times: 1,
        when: &(&1.step == :open_pr)
      )

    on_exit(fn -> Fault.clear(ref) end)

    result =
      Ledger.open(root, id, false, fn journal ->
        {:ok, issue} = Ledger.read(journal)
        {:ok, issue} = Ledger.transition(journal, issue, :working, %{"head" => @head})
        {:ok, issue} = Ledger.plan(journal, issue, "open_pr")
        effect_id = issue.effect.id

        assert {:error, _} =
                 Delivery.open(ctx, issue, EffectJournal.wrap(journal, :open_pr), effect_id)

        assert Fault.hits(ref) == 1
        assert {:ok, [{_, %{id: ^effect_id}}]} = Journal.list_unresolved(journal, 1, 4, 5_000)
        assert {:ok, _} = Journal.reconcile(journal, &Delivery.reconcile(ctx, &1), 5_000)

        assert {:ok, %{effect: %{outcome: %{status: :succeeded, details: details}}}} =
                 Ledger.read(journal)

        assert {:ok, 1} = Delivery.pr_number(ctx, issue, effect_id, details)
        {:ok, :recovered}
      end)

    assert {:ok, :recovered} = result

    for request <- FakeGitHub.requests(server) do
      assert request.headers["user-agent"] == "factory-recovery-test/1.0"
      assert request.headers["x-github-api-version"] == "2022-11-28"
    end

    assert Enum.frequencies_by(FakeGitHub.requests(server), & &1.method) == %{
             "POST" => 1,
             "GET" => 4
           }
  end
end
