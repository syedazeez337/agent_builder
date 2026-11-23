defmodule AB.Bench.ReportTest do
  use ExUnit.Case, async: true

  alias AB.Bench.Report

  test "renders partial reports with skipped accuracy and index" do
    report = %{
      status: :partial,
      accuracy: %{status: :skipped, reason: :index_adapter_required},
      timings: %{
        index: %{files: 2_000, target_ms: 15_000, status: :skipped, elapsed_us: nil},
        open_file: %{
          lines: 10_000,
          target_ms: 250,
          status: :passed,
          elapsed_us: 12_500,
          implementation: "AB.Bench.Source"
        },
        render_graph: [
          %{
            engine: :layered,
            nodes: 2_000,
            target_ms: 5_000,
            status: :passed,
            elapsed_us: 500_000
          }
        ]
      },
      cleanup: :passed
    }

    text = Report.text(report)
    assert text =~ "Explorer benchmark (partial)"
    assert text =~ "Accuracy skipped (index adapter required)"
    assert text =~ "Index 2000 files skipped (index adapter required, target 15000 ms)"
    assert text =~ "Open 10000 lines using AB.Bench.Source passed (12.500 ms, target 250 ms)"
    assert text =~ "Render 2000 nodes (layered) passed (500.000 ms, target 5000 ms)"
    refute text =~ "Fixture cleanup failed"
  end

  test "renders accuracy discrepancies, fixture errors, timing failures and cleanup errors" do
    report = %{
      status: :failed,
      accuracy: %{
        status: :failed,
        totals: %{passed: 0, planned: 3, queries: 2, precision: nil, recall: nil},
        fixtures: [
          %{
            name: "elixir",
            status: :failed,
            incremental_matches_rebuild: false,
            cases: [
              %{
                phase: :refreshed,
                name: "old-symbol-removed",
                status: :failed,
                error: nil,
                missing: [],
                unexpected: ["Fixture.Elixir.Legacy.run/1"]
              },
              %{
                phase: :before,
                name: "elixir-doc-search",
                status: :failed,
                error: %{kind: :adapter_error, callback: :query},
                missing: nil,
                unexpected: nil
              }
            ]
          },
          %{
            name: "erlang",
            status: :failed,
            error: :timeout,
            incremental_matches_rebuild: nil,
            cases: []
          }
        ]
      },
      timings: %{
        index: %{
          files: 2_000,
          target_ms: 15_000,
          status: :failed,
          elapsed_us: nil,
          error: :timeout
        },
        open_file: %{
          lines: 10_000,
          target_ms: 250,
          status: :failed,
          elapsed_us: 300_000,
          error: :over_target,
          implementation: "AB.Bench.Source"
        },
        render_graph: []
      },
      cleanup: %{status: :failed, error: :eacces}
    }

    discrepancy =
      "refreshed/old-symbol-removed missing [], unexpected [\"Fixture.Elixir.Legacy.run/1\"]"

    open_failure =
      "Open 10000 lines using AB.Bench.Source failed (300.000 ms, target 250 ms, :over_target)"

    text = Report.text(report)
    assert text =~ "Explorer benchmark (failed)"
    assert text =~ "precision unavailable, recall unavailable"
    assert text =~ "elixir failed (incremental matches rebuild: false)"
    assert text =~ discrepancy
    assert text =~ "before/elixir-doc-search %{callback: :query, kind: :adapter_error}"
    assert text =~ "erlang failed (:timeout)"
    assert text =~ "Index 2000 files failed (unavailable, target 15000 ms, :timeout)"
    assert text =~ open_failure
    assert text =~ "Fixture cleanup failed (:eacces)"
  end

  test "returns a tagged error when a report cannot be encoded as JSON" do
    assert {:error, _error} = Report.json(%{bad: self()})
  end
end
