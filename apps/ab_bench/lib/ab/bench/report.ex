defmodule AB.Bench.Report do
  @moduledoc "Text and JSON output for version 1 benchmark reports."

  @doc "Encodes the versioned report as one JSON object."
  @spec json(AB.Bench.report()) :: {:ok, binary()} | {:error, term()}
  def json(report) do
    {:ok, JSON.encode!(report)}
  rescue
    error in [ArgumentError, Protocol.UndefinedError] -> {:error, error}
  end

  @doc "Formats accuracy, discrepancies and performance measurements for a terminal."
  @spec text(AB.Bench.report()) :: String.t()
  def text(report) do
    index = report.timings.index
    open = report.timings.open_file
    layouts = report.timings.render_graph

    [
      "Explorer benchmark (#{report.status})",
      accuracy(report.accuracy),
      timing("Index #{index.files} files", index),
      timing("Open #{open.lines} lines using #{open.implementation}", open),
      Enum.map(layouts, fn graph ->
        timing("Render #{graph.nodes} nodes (#{graph.engine})", graph)
      end),
      cleanup(report.cleanup)
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp accuracy(%{status: :skipped}), do: "Accuracy skipped (index adapter required)"

  defp accuracy(%{status: status, totals: totals, fixtures: fixtures}) do
    [
      "Accuracy #{status} (#{totals.passed}/#{totals.planned} queries passed, " <>
        "#{totals.queries} evaluated, " <>
        "precision #{percent(totals.precision)}, recall #{percent(totals.recall)})",
      Enum.map(fixtures, &fixture/1)
    ]
  end

  defp fixture(fixture) do
    heading = "  #{fixture.name} #{fixture.status}"

    detail =
      case fixture do
        %{error: reason} -> " (#{inspect(reason)})"
        %{incremental_matches_rebuild: equal?} -> " (incremental matches rebuild: #{equal?})"
      end

    [
      heading <> detail,
      for %{status: :failed} = row <- fixture.cases do
        "    #{row.phase}/#{row.name} " <> discrepancy(row)
      end
    ]
  end

  defp discrepancy(%{error: error}) when not is_nil(error), do: inspect(error)

  defp discrepancy(row) do
    "missing #{inspect(row.missing)}, unexpected #{inspect(row.unexpected)}"
  end

  defp timing(label, %{status: :skipped, target_ms: target}) do
    "#{label} skipped (index adapter required, target #{target} ms)"
  end

  defp timing(label, measurement) do
    parts = [format_us(measurement.elapsed_us), "target #{measurement.target_ms} ms"]
    parts = append_probe_timing(parts, measurement)
    parts = if measurement[:error], do: parts ++ [inspect(measurement.error)], else: parts
    "#{label} #{measurement.status} (#{Enum.join(parts, ", ")})"
  end

  defp append_probe_timing(parts, measurement) do
    case {measurement[:probe_elapsed_us], measurement[:probes], measurement[:files]} do
      {us, %{checked: checked}, files} when is_integer(us) and is_integer(files) ->
        parts ++ ["probes #{checked}/#{files} in #{format_us(us)}"]

      {us, _probes, _files} when is_integer(us) ->
        parts ++ ["probes #{format_us(us)}"]

      _ ->
        parts
    end
  end

  defp format_us(nil), do: "unavailable"
  defp format_us(us), do: "#{:erlang.float_to_binary(us / 1_000, decimals: 3)} ms"

  defp cleanup(:passed), do: []
  defp cleanup(%{error: reason}), do: "Fixture cleanup failed (#{inspect(reason)})"

  defp percent(nil), do: "unavailable"
  defp percent(ratio), do: "#{Float.round(ratio * 100, 2)}%"
end
