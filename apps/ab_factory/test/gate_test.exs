defmodule AB.Factory.GateTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Factory.Gate
  alias AB.Workspace.Receipt

  @head String.duplicate("a", 40)
  @receipt %Receipt{commit: @head, checks: ["test"], result: :passed, time: 0}
  @review %{"verdict" => "approve", "head" => @head, "policy" => 1, "findings" => []}

  test "tier C requires an owner decision for the reviewed commit" do
    assert {:ok, :ready_to_merge} = Gate.evaluate("B", @head, @receipt, @review, nil)
    assert {:ok, :held_for_owner} = Gate.evaluate("C", @head, @receipt, @review, nil)
    assert {:ok, :ready_to_merge} = Gate.evaluate("C", @head, @receipt, @review, @head)
    assert {:ok, :held_for_owner} = Gate.evaluate("C", @head, @receipt, @review, "stale")
    assert {:error, _} = Gate.evaluate("A", @head, @receipt, %{@review | "policy" => 2}, nil)
  end

  property "changing any digit of the reviewed head invalidates approval" do
    check all(offset <- integer(0..39), digit <- member_of(~w(b c d e f 0 1))) do
      other = String.slice(@head, 0, offset) <> digit <> String.slice(@head, offset + 1, 40)
      assert {:error, _} = Gate.evaluate("A", other, @receipt, @review, nil)
      assert {:error, _} = Gate.evaluate("A", @head, @receipt, %{@review | "head" => other}, nil)
    end
  end
end
