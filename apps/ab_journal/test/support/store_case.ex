defmodule AB.Journal.StoreCase do
  @moduledoc """
  Shared ExUnit contract for a store implementing both journal behaviours.

  Use this case and supply a setup callback returning an empty, open
  `:journal`, its stored `:run`, and the `:backend` and `:config` used to
  open it. Each test needs its own run and backend state.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias AB.Data.ID
      alias AB.Journal
      alias AB.Journal.{EffectIntent, EffectOutcome, OperatorHold, Record}

      @journal_timeout 2_000

      test "appends and folds in per-run sequence order", %{journal: journal} do
        assert {:ok, %Record{sequence: 1, run_id: run_id}} =
                 Journal.append(journal, "step", %{"value" => 1}, @journal_timeout)

        assert {:ok, %Record{sequence: 2, run_id: ^run_id} = second} =
                 Journal.append(journal, "step", %{"value" => 2}, @journal_timeout)

        assert {:ok, %Record{sequence: 3, run_id: ^run_id} = third} =
                 Journal.append(journal, "step", %{"value" => 3}, @journal_timeout)

        assert :ok = Record.validate(second)
        assert {:ok, [^second]} = Journal.read(journal, 2, 1, @journal_timeout)
        assert {:ok, [^second, ^third] = records} = Journal.read(journal, 2, 2, @journal_timeout)

        assert Enum.reduce(records, [], fn record, acc -> [record.payload["value"] | acc] end) ==
                 [3, 2]

        assert {:ok, []} = Journal.read(journal, 4, 1, @journal_timeout)
      end

      test "sync reports the last sequence covered by the effect boundary", %{journal: journal} do
        assert {:ok, 0} = Journal.sync(journal)
        intent = %EffectIntent{id: ID.new!("effect"), operation: "tool.call", arguments: %{}}

        assert {:ok, %Record{sequence: 1, kind: "effect_intent", payload: ^intent} = first} =
                 Journal.record_intent(journal, intent, @journal_timeout)

        assert {:ok, 1} = Journal.sync(journal, @journal_timeout)

        assert {:ok, %Record{sequence: 2} = second} =
                 Journal.append(journal, "step", %{}, @journal_timeout)

        outcome = %EffectOutcome{intent_id: intent.id, status: :succeeded}

        assert {:ok, %Record{sequence: 3, kind: "effect_outcome", payload: ^outcome} = third} =
                 Journal.record_outcome(journal, outcome, @journal_timeout)

        assert {:ok, 3} = Journal.sync(journal, @journal_timeout)
        assert {:ok, 3} = Journal.sync(journal, @journal_timeout)

        assert {:ok, [^first, ^second, ^third] = records} =
                 Journal.read(journal, 1, 3, @journal_timeout)

        Enum.each(records, fn record -> assert :ok = Record.validate(record) end)
        assert {:ok, []} = Journal.list_unresolved(journal, 1, 10, @journal_timeout)
      end

      test "a missing outcome is unresolved and an ambiguous outcome is held", %{journal: journal} do
        intent = %EffectIntent{id: ID.new!("effect"), operation: "git.publish", arguments: %{}}

        assert {:ok, %Record{sequence: 1}} =
                 Journal.record_intent(journal, intent, @journal_timeout)

        assert {:ok, 1} = Journal.sync(journal, @journal_timeout)
        assert {:ok, [{1, ^intent}]} = Journal.list_unresolved(journal, 1, 1, @journal_timeout)
        assert {:ok, []} = Journal.list_unresolved(journal, 2, 1, @journal_timeout)
        assert {:ok, []} = Journal.list_operator_holds(journal, 1, 10, @journal_timeout)

        outcome = %EffectOutcome{intent_id: intent.id, status: :ambiguous}

        assert {:ok, %Record{sequence: 2}} =
                 Journal.record_outcome(journal, outcome, @journal_timeout)

        assert {:ok, 2} = Journal.sync(journal, @journal_timeout)
        assert {:ok, []} = Journal.list_unresolved(journal, 1, 10, @journal_timeout)

        assert {:ok, [{2, %OperatorHold{intent: ^intent, outcome: ^outcome}}]} =
                 Journal.list_operator_holds(journal, 1, 10, @journal_timeout)

        assert {:ok, []} = Journal.list_operator_holds(journal, 3, 10, @journal_timeout)
      end

      test "pages unresolved intents and operator holds in journal order", %{journal: journal} do
        [first, second, third, fourth, fifth, sixth] =
          for sequence <- 1..6 do
            intent = %EffectIntent{id: ID.new!("effect"), operation: "tool.call", arguments: %{}}

            assert {:ok, %Record{sequence: ^sequence}} =
                     Journal.record_intent(journal, intent, @journal_timeout)

            intent
          end

        [hold_a, hold_b, hold_c] =
          for {intent, sequence} <- [{sixth, 7}, {fourth, 8}, {second, 9}] do
            outcome = %EffectOutcome{intent_id: intent.id, status: :ambiguous}

            assert {:ok, %Record{sequence: ^sequence}} =
                     Journal.record_outcome(journal, outcome, @journal_timeout)

            %OperatorHold{intent: intent, outcome: outcome}
          end

        assert {:ok, 9} = Journal.sync(journal, @journal_timeout)

        assert {:ok, [{1, ^first}, {3, ^third}]} =
                 Journal.list_unresolved(journal, 1, 2, @journal_timeout)

        assert {:ok, [{5, ^fifth}]} = Journal.list_unresolved(journal, 4, 2, @journal_timeout)
        assert {:ok, []} = Journal.list_unresolved(journal, 6, 2, @journal_timeout)

        assert {:ok, [{7, ^hold_a}, {8, ^hold_b}]} =
                 Journal.list_operator_holds(journal, 1, 2, @journal_timeout)

        assert {:ok, [{9, ^hold_c}]} =
                 Journal.list_operator_holds(journal, 9, 2, @journal_timeout)

        assert {:ok, []} = Journal.list_operator_holds(journal, 10, 2, @journal_timeout)
      end

      test "rejects bad input without appending", %{journal: journal} do
        assert {:error, {:invalid_input, :kind}} =
                 Journal.append(journal, :step, %{}, @journal_timeout)

        for kind <- ["effect_intent", "effect_outcome"] do
          assert {:error, {:invalid_input, :kind}} =
                   Journal.append(journal, kind, %{}, @journal_timeout)
        end

        assert {:error, {:invalid_input, :payload}} =
                 Journal.append(journal, "step", %{"data" => <<255>>}, @journal_timeout)

        assert {:error, {:invalid_input, :payload}} =
                 Journal.append(
                   journal,
                   "step",
                   %{"data" => String.duplicate("x", 5_000)},
                   @journal_timeout
                 )

        assert {:error, {:invalid_input, :sequence}} =
                 Journal.read(journal, 0, 10, @journal_timeout)

        assert {:error, {:invalid_input, :limit}} = Journal.read(journal, 1, 0, @journal_timeout)

        assert {:error, {:invalid_input, :limit}} =
                 Journal.read(journal, 1, 129, @journal_timeout)

        assert {:error, {:invalid_input, :limit}} =
                 Journal.list_unresolved(journal, 1, 129, @journal_timeout)

        assert {:error, {:invalid_input, :limit}} =
                 Journal.list_operator_holds(journal, 1, 129, @journal_timeout)

        assert {:error, {:invalid_input, :timeout}} = Journal.sync(journal, :infinity)
        assert {:error, :timeout} = Journal.sync(journal, 0)

        outcome = %EffectOutcome{intent_id: ID.new!("effect"), status: :failed}

        assert {:error, :unknown_intent} =
                 Journal.record_outcome(journal, outcome, @journal_timeout)

        invalid = %{outcome | status: "failed"}

        assert {:error, {:invalid_input, :status}} =
                 Journal.record_outcome(journal, invalid, @journal_timeout)

        assert {:ok, 0} = Journal.sync(journal, @journal_timeout)
      end

      test "rejects duplicate intent and outcome writes", %{journal: journal} do
        intent = %EffectIntent{id: ID.new!("effect"), operation: "git.publish", arguments: %{}}
        outcome = %EffectOutcome{intent_id: intent.id, status: :failed}

        assert {:ok, %Record{sequence: 1}} =
                 Journal.record_intent(journal, intent, @journal_timeout)

        assert {:error, :duplicate_intent} =
                 Journal.record_intent(journal, intent, @journal_timeout)

        assert {:ok, %Record{sequence: 2}} =
                 Journal.record_outcome(journal, outcome, @journal_timeout)

        assert {:error, :duplicate_outcome} =
                 Journal.record_outcome(journal, outcome, @journal_timeout)

        assert {:ok, []} = Journal.list_unresolved(journal, 1, 10, @journal_timeout)
        assert {:ok, []} = Journal.list_operator_holds(journal, 1, 10, @journal_timeout)
      end

      test "close invalidates the handle", %{journal: journal} do
        assert {:ok, :closed} = Journal.close(journal, @journal_timeout)
        assert {:error, :closed} = Journal.sync(journal, @journal_timeout)
      end

      test "reopening by ID returns the stored run and preserves its sequence", %{
        journal: journal,
        run: run,
        backend: backend,
        config: config
      } do
        assert {:ok, %Record{sequence: 1} = first} =
                 Journal.append(journal, "step", %{}, @journal_timeout)

        assert {:ok, 1} = Journal.sync(journal, @journal_timeout)
        assert {:ok, :closed} = Journal.close(journal, @journal_timeout)

        candidate = %{run | created_at_ms: run.created_at_ms + 1}

        assert {:ok, {reopened, ^run}} =
                 Journal.open(backend, config, candidate, @journal_timeout)

        assert {:ok, [^first]} = Journal.read(reopened, 1, 1, @journal_timeout)

        assert {:ok, %Record{sequence: 2}} =
                 Journal.append(reopened, "step", %{}, @journal_timeout)
      end
    end
  end
end
