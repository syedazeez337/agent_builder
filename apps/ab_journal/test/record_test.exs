defmodule AB.Journal.RecordTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Data.ID
  alias AB.Journal.{EffectIntent, EffectOutcome, OperatorHold, Record, Run}

  property "valid records round-trip through validation and reject sequence changes" do
    run_id = ID.new!("run")

    check all(
            sequence <- integer(1..1_000_000),
            payload <- map_of(string(:alphanumeric, max_length: 20), integer(), max_length: 10)
          ) do
      assert {:ok, %Record{} = record} = Record.new(run_id, sequence, "step", payload)
      assert :ok = Record.validate(record)
      assert {:error, :checksum_mismatch} = Record.validate(%{record | sequence: sequence + 1})
    end
  end

  property "payloads beyond the byte budget are rejected" do
    run_id = ID.new!("run")

    check all(size <- integer(4_097..8_192)) do
      assert {:error, {:invalid_input, :payload}} =
               Record.new(run_id, 1, "step", %{"blob" => String.duplicate("x", size)})
    end
  end

  test "rejects unknown versions without interpreting their payload" do
    run = %Run{id: ID.new!("run"), created_at_ms: 0}
    assert :ok = Run.validate(run)
    assert {:error, :unsupported_version} = Run.validate(%{run | schema_version: 2})
    assert {:error, {:invalid_input, :run_id}} = Run.validate(%{run | id: "bad"})

    assert {:ok, record} = Record.new(run.id, 1, "step", %{})
    assert {:error, :unsupported_version} = Record.validate(%{record | schema_version: 2})
  end

  test "hold validation requires matching IDs and an ambiguous outcome" do
    intent = %EffectIntent{id: ID.new!("effect"), operation: "git.publish", arguments: %{}}
    outcome = %EffectOutcome{intent_id: intent.id, status: :ambiguous}
    hold = %OperatorHold{intent: intent, outcome: outcome}
    assert :ok = OperatorHold.validate(hold)

    assert {:error, {:invalid_input, :operator_hold}} =
             OperatorHold.validate(%{hold | outcome: %{outcome | status: :succeeded}})

    assert {:error, {:invalid_input, :operator_hold}} =
             OperatorHold.validate(%{hold | outcome: %{outcome | intent_id: ID.new!("effect")}})
  end
end
