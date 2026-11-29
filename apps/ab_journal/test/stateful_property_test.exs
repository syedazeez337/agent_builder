defmodule AB.Journal.StatefulPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.ID
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome, Run}

  @moduletag :tmp_dir
  @timeout 5_000

  defp step_gen do
    one_of([
      {:append, string(:alphanumeric, min_length: 1, max_length: 24)},
      {:intent, string([?a..?z], min_length: 1, max_length: 16)},
      {:outcome, member_of([:succeeded, :failed])},
      constant(:sync),
      constant(:reopen)
    ])
  end

  property "AB.Journal.Disk preserves monotonic sequences, records, and unresolved intents across reopens",
           %{tmp_dir: root} do
    check all(steps <- list_of(step_gen(), min_length: 1, max_length: 25), max_runs: 25) do
      dir = Path.join(root, "j_#{System.unique_integer([:positive])}")
      run_id = ID.new!("run")
      run = %Run{id: run_id, created_at_ms: System.system_time(:millisecond)}
      {:ok, {journal, _stored}} = Journal.open(AB.Journal.Disk, [root: dir], run, @timeout)

      model = %{
        seq: 0,
        unresolved: MapSet.new(),
        intent_order: [],
        kinds: []
      }

      {journal, model} =
        Enum.reduce(steps, {journal, model}, fn step, {j, m} ->
          case step do
            {:append, text} ->
              {:ok, rec} = Journal.append(j, "note", %{"text" => text}, @timeout)
              assert rec.sequence == m.seq + 1
              {j, %{m | seq: rec.sequence, kinds: m.kinds ++ ["note"]}}

            {:intent, op} ->
              id = ID.new!()
              intent = %EffectIntent{id: id, operation: op, arguments: %{"op" => op}}
              {:ok, rec} = Journal.record_intent(j, intent, @timeout)
              assert rec.sequence == m.seq + 1

              {j,
               %{
                 m
                 | seq: rec.sequence,
                   unresolved: MapSet.put(m.unresolved, id),
                   intent_order: m.intent_order ++ [id],
                   kinds: m.kinds ++ ["effect_intent"]
               }}

            {:outcome, status} ->
              case Enum.find(m.intent_order, &MapSet.member?(m.unresolved, &1)) do
                nil ->
                  {j, m}

                id ->
                  outcome = %EffectOutcome{intent_id: id, status: status, details: %{}}
                  {:ok, rec} = Journal.record_outcome(j, outcome, @timeout)
                  assert rec.sequence == m.seq + 1

                  {j,
                   %{
                     m
                     | seq: rec.sequence,
                       unresolved: MapSet.delete(m.unresolved, id),
                       kinds: m.kinds ++ ["effect_outcome"]
                   }}
              end

            :sync ->
              assert {:ok, synced} = Journal.sync(j, @timeout)
              assert synced == m.seq
              {j, m}

            :reopen ->
              assert {:ok, _} = Journal.sync(j, @timeout)
              assert {:ok, :closed} = Journal.close(j, @timeout)
              {:ok, {j2, _}} = Journal.open(AB.Journal.Disk, [root: dir], run, @timeout)
              {j2, m}
          end
        end)

      try do
        {:ok, records} = Journal.read(journal, 1, max(model.seq, 1), @timeout)
        assert length(records) == model.seq

        assert Enum.map(records, & &1.sequence) ==
                 if(model.seq == 0, do: [], else: Enum.to_list(1..model.seq))

        assert Enum.map(records, & &1.kind) == model.kinds

        {:ok, unresolved} = Journal.list_unresolved(journal, 1, 100, @timeout)

        assert MapSet.new(Enum.map(unresolved, fn {_seq, intent} -> intent.id end)) ==
                 model.unresolved
      after
        Journal.close(journal, @timeout)
      end
    end
  end
end
