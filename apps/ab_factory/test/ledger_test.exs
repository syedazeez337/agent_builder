defmodule AB.Factory.LedgerTest do
  use ExUnit.Case
  use ExUnitProperties

  alias AB.Factory
  alias AB.Factory.{Ledger, Review}
  alias AB.Journal
  alias AB.Observe.Fault

  @moduletag :tmp_dir
  @fields %{
    "title" => "Add greeting",
    "body" => "Create a file.",
    "repo" => "owner/repo",
    "base" => "main",
    "tier" => "C"
  }

  test "reopens the ledger in creation order and rejects invalid IDs and owner decisions", %{
    tmp_dir: root
  } do
    assert {:ok, first} = Factory.add(root, @fields)
    assert {:ok, second} = Factory.add(root, @fields)
    assert {:error, :invalid_id} = Factory.status(root, "../outside")
    assert {:error, :not_held_for_owner} = Factory.decide(root, first, :approve)

    assert {:ok, [%{id: ^first, phase: :queued}, %{id: ^second, phase: :queued}]} =
             Factory.status(root)
  end

  test "a locked issue cannot take another writer", %{tmp_dir: root} do
    assert {:ok, id} = Factory.add(root, @fields)
    assert {:ok, normalized} = AB.Factory.Config.normalize(root)

    Ledger.exclusive(Ledger.key(normalized, id), fn ->
      assert {:error, :busy} = Factory.decide(root, id, :reject)
      assert {:error, :busy} = Factory.status(root, id)
    end)
  end

  test "a failed journal append never produces a queued issue", %{tmp_dir: root} do
    ref = Fault.error_at([:journal, :append], :enospc, scope: :global, times: 1)
    on_exit(fn -> Fault.clear(ref) end)
    assert {:error, {:storage, :enospc}} = Factory.add(root, @fields)
    assert Fault.hits(ref) == 1
    assert {:ok, []} = Factory.status(root)
  end

  test "the supervision tree converges under chaos without losing a queued issue", %{
    tmp_dir: root
  } do
    {:ok, id} = Factory.add(root, @fields)
    read = fn -> match?({:ok, [%{id: ^id, phase: :queued}]}, Factory.status(root)) end

    assert {:ok, %{kills: kills, converged?: true}} =
             AB.Observe.Chaos.run(AB.Factory.Supervisor,
               kills: 3,
               include: :supervisors,
               seed: 13,
               load: read,
               check: read
             )

    assert length(kills) == 3
    assert read.()
  end

  test "an unknown intent stays held across journal reopen", %{tmp_dir: root} do
    {:ok, id} = Factory.add(root, @fields)

    {:ok, effect_id} =
      Ledger.open(root, id, false, fn journal ->
        {:ok, issue} = Ledger.read(journal)
        {:ok, issue} = Ledger.transition(journal, issue, :working)
        {:ok, issue} = Ledger.plan(journal, issue, "worker")

        intent = %Journal.EffectIntent{
          id: issue.effect.id,
          operation: "factory.worker",
          arguments: %{}
        }

        {:ok, _} = Journal.record_intent(journal, intent, 5_000)
        {:ok, _} = Journal.sync(journal)
        {:ok, intent.id}
      end)

    assert {:ok, _} = Ledger.open(root, id, false, &Journal.reconcile(&1, nil, 5_000))

    assert {:ok, _} =
             Ledger.open(root, id, false, fn journal ->
               assert {:ok,
                       %{
                         phase: :working,
                         effect: %{id: ^effect_id, outcome: %{status: :ambiguous}}
                       }} =
                        Ledger.read(journal)

               assert {:ok, [{_, %{intent: %{id: ^effect_id}}}]} =
                        Journal.list_operator_holds(journal, 1, 8, 5_000)

               {:ok, :held}
             end)
  end

  property "arbitrary findings are rejected when there is no supported verdict" do
    check all(text <- string(:printable, max_length: 100)) do
      payload = JSON.encode!(%{"verdict" => "retry", "findings" => [text]})
      assert {:error, :invalid_verdict} = Review.decode(payload, [])
    end
  end

  test "verdict parsing is strict and redacts findings" do
    assert {:error, :invalid_verdict} =
             Review.decode(
               ~s({"verdict":"request_changes","verdict":"approve","findings":[]}),
               []
             )

    assert {:error, :invalid_verdict} =
             Review.decode(~s({"verdict":"request_changes","findings":[]}), [])

    assert {:error, :invalid_verdict} =
             Review.decode(~s({"verdict":"approve","findings":[],"head":"x"}), [])

    assert {:ok, %{"findings" => ["Use [REDACTED]."]}} =
             Review.decode(~s({"verdict":"request_changes","findings":["Use fixture_value."]}), [
               "fixture_value"
             ])
  end
end
