defmodule AB.Bench.AccuracyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Bench.Accuracy

  property "scoring is invariant to ordering and repeated symbols" do
    check all(
            ids <- uniq_list_of(integer(1..100), max_length: 20),
            added <- uniq_list_of(integer(101..200), max_length: 20)
          ) do
      expected = Enum.map(ids, &"Example.f#{&1}/1")
      actual = expected |> Enum.take_every(2) |> Kernel.++(Enum.map(added, &"Example.f#{&1}/1"))
      test_case = test_case(expected)

      score = Accuracy.compare(test_case, actual)
      assert score == Accuracy.compare(test_case, Enum.reverse(actual) ++ actual)
      assert score.missing == expected -- actual
      assert MapSet.new(score.unexpected) == MapSet.new(actual -- expected)

      totals = Accuracy.totals([score])
      assert totals.matched + totals.missing == length(expected)
      assert totals.matched + totals.unexpected == length(actual)
      assert totals.passed == if(score.missing == [] and score.unexpected == [], do: 1, else: 0)
    end
  end

  test "an invented dynamic target and a missing definition reduce micro accuracy" do
    absent = Accuracy.compare(test_case([]), ["Invented.target/1"])

    half =
      Accuracy.compare(test_case(["Example.first/1", "Example.second/1"]), ["Example.first/1"])

    assert %{
             queries: 2,
             passed: 0,
             matched: 1,
             unexpected: 1,
             missing: 1,
             precision: 0.5,
             recall: 0.5
           } =
             Accuracy.totals([absent, half])

    assert %{status: :passed} = Accuracy.compare(test_case([]), [])
  end

  test "rejects oversized, malformed and control-bearing query results" do
    for invalid <- [
          %{},
          "Example.call/1",
          [""],
          [<<255>>],
          ["invalid\nsymbol"],
          [<<0>>],
          [String.duplicate("x", 257)],
          [42],
          ["Example.call/1" | :improper],
          List.duplicate("Example.call/1", 1_025)
        ] do
      assert %{status: :failed, error: :invalid_symbols, actual: nil} =
               Accuracy.compare(test_case(["Example.call/1"]), invalid)
    end
  end

  test "an enclosing module returned by search is flagged as unexpected" do
    test_case = %{
      name: "elixir-doc-search",
      query: %{kind: :search, input: "quuxchecksum"},
      expected: ["Fixture.Elixir.Walk.checksum/1"]
    }

    actual = ["Fixture.Elixir.Walk", "Fixture.Elixir.Walk.checksum/1"]
    score = Accuracy.compare(test_case, actual)

    assert score.status == :failed
    assert score.missing == []
    assert score.unexpected == ["Fixture.Elixir.Walk"]
  end

  test "query errors count against precision and recall so failures never report 100%" do
    errored_non_empty = %{
      name: "def",
      query: %{kind: :definition, input: "Example.f/1"},
      expected: ["Example.f/1"],
      status: :failed,
      actual: nil,
      missing: nil,
      unexpected: nil,
      error: %{kind: :adapter_error, callback: :query}
    }

    errored_empty = %{
      name: "absent",
      query: %{kind: :callees, input: "Example.dispatch/2"},
      expected: [],
      status: :failed,
      actual: nil,
      missing: nil,
      unexpected: nil,
      error: %{kind: :adapter_error, callback: :query}
    }

    assert %{errors: 1, precision: p1, recall: r1, passed: 0, queries: 1} =
             Accuracy.totals([errored_non_empty])

    assert p1 == 0.0
    assert r1 == 0.0

    assert %{errors: 1, precision: p2, recall: r2, passed: 0, queries: 1} =
             Accuracy.totals([errored_empty])

    assert p2 == 0.0
    assert r2 == 0.0

    passed = Accuracy.compare(test_case(["Example.first/1"]), ["Example.first/1"])
    mixed = Accuracy.totals([passed, errored_empty])
    assert mixed.errors == 1
    assert mixed.precision < 1.0
    assert mixed.recall < 1.0
  end

  test "an interrupted suite with zero evaluated queries has no accuracy score" do
    assert %{queries: 0, precision: nil, recall: nil} = Accuracy.totals([])
  end

  defp test_case(expected),
    do: %{name: "search", query: %{kind: :search, input: "example"}, expected: expected}
end
