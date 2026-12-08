defmodule AB.Index.BenchTest do
  use ExUnit.Case, async: false

  alias AB.Bench
  alias AB.Index.BenchAdapter

  @tag timeout: 120_000
  test "passes Rung 19 accuracy (precision 1.0, recall 1.0, incremental == rebuild) and 2,000-file scale target" do
    assert {:ok, report} = Bench.run(adapter: BenchAdapter)

    assert report.status == :passed,
           "Expected AB.Bench to pass, got report:\n#{inspect(report, pretty: true)}"
  end
end
