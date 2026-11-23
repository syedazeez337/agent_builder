defmodule AB.Bench.Accuracy do
  @moduledoc false

  alias AB.Bench.{Fixtures, Watcher, Workspace}

  @max_symbols 1_024
  @max_symbol_bytes 256

  @spec run(module(), Path.t(), Fixtures.fixture()) :: map()
  def run(adapter, root, fixture) do
    with :ok <- Workspace.write(root, fixture.files),
         {:ok, index} <- callback(adapter, :index, [root]) do
      Watcher.set_handle(adapter, index)

      case run_before_and_refresh(adapter, root, fixture, index) do
        {:ok, before, refreshed} ->
          run_rebuild(adapter, root, fixture, before, refreshed)

        {:error, reason, cases} ->
          failed(fixture.name, reason, cases)
      end
    else
      {:error, reason} -> failed(fixture.name, reason, [])
    end
  end

  @spec resolve(module(), term(), [Fixtures.query_case()]) :: [map()]
  def resolve(adapter, index, cases) do
    Enum.map(cases, &resolve_case(adapter, index, &1))
  end

  @spec resolve_case(module(), term(), Fixtures.query_case()) :: map()
  def resolve_case(adapter, index, %{query: query} = test_case) do
    case callback(adapter, :query, [index, query]) do
      {:ok, symbols} -> compare(test_case, symbols)
      {:error, reason} -> result(test_case, reason)
    end
  end

  @spec compare(Fixtures.query_case(), term()) :: map()
  def compare(test_case, actual) do
    case normalize(actual, @max_symbols, []) do
      {:ok, actual} ->
        missing = test_case.expected -- actual
        unexpected = actual -- test_case.expected

        result(test_case, nil)
        |> Map.merge(%{
          status: if(missing == [] and unexpected == [], do: :passed, else: :failed),
          actual: actual,
          missing: missing,
          unexpected: unexpected
        })

      :error ->
        result(test_case, :invalid_symbols)
    end
  end

  @spec totals([map()], [map()] | nil) :: map()
  def totals(rows, planned_cases \\ nil)

  def totals([], nil) do
    %{
      matched: 0,
      missing: 0,
      unexpected: 0,
      errors: 0,
      precision: nil,
      recall: nil,
      queries: 0,
      passed: 0
    }
  end

  def totals(rows, planned_cases) do
    base_counts =
      Enum.reduce(rows, %{matched: 0, missing: 0, unexpected: 0, errors: 0}, fn row, counts ->
        if row.error do
          %{counts | errors: counts.errors + 1, missing: counts.missing + length(row.expected)}
        else
          %{
            counts
            | matched: counts.matched + length(row.expected) - length(row.missing),
              missing: counts.missing + length(row.missing),
              unexpected: counts.unexpected + length(row.unexpected)
          }
        end
      end)

    {counts, extra} =
      if is_list(planned_cases) do
        evaluated_keys =
          MapSet.new(rows, fn row ->
            {Map.get(row, :fixture), Map.get(row, :phase), row.name}
          end)

        missing_cases =
          Enum.reject(planned_cases, fn planned ->
            MapSet.member?(evaluated_keys, {planned.fixture, planned.phase, planned.name})
          end)

        updated =
          Enum.reduce(missing_cases, base_counts, fn planned, acc ->
            %{acc | errors: acc.errors + 1, missing: acc.missing + length(planned.expected)}
          end)

        {updated, %{planned: length(planned_cases), unevaluated: length(missing_cases)}}
      else
        {base_counts, %{}}
      end

    precision =
      if rows == [] and counts.errors == 0 do
        nil
      else
        ratio(counts.matched, counts.unexpected + counts.errors)
      end

    recall =
      if rows == [] and counts.errors == 0 do
        nil
      else
        ratio(counts.matched, counts.missing + counts.errors)
      end

    counts
    |> Map.merge(%{
      precision: precision,
      recall: recall,
      queries: length(rows),
      passed: Enum.count(rows, &(&1.status == :passed))
    })
    |> Map.merge(extra)
  end

  @spec callback(module(), atom(), [term()]) :: {:ok, term()} | {:error, map()}
  def callback(adapter, function, args) do
    try do
      case apply(adapter, function, args) do
        {:ok, _} = ok -> ok
        {:error, _} -> {:error, %{kind: :adapter_error, callback: function}}
        _ -> {:error, %{kind: :invalid_adapter_return, callback: function}}
      end
    rescue
      _ -> {:error, %{kind: :adapter_exception, callback: function}}
    catch
      _, _ -> {:error, %{kind: :adapter_exit, callback: function}}
    end
  end

  @spec close(module(), term()) :: :ok | {:error, map()}
  def close(adapter, index) do
    if function_exported?(adapter, :close, 1) do
      try do
        case adapter.close(index) do
          :ok -> :ok
          {:error, _} -> {:error, %{kind: :adapter_error, callback: :close}}
          _ -> {:error, %{kind: :invalid_adapter_return, callback: :close}}
        end
      rescue
        _ -> {:error, %{kind: :adapter_exception, callback: :close}}
      catch
        _, _ -> {:error, %{kind: :adapter_exit, callback: :close}}
      end
    else
      :ok
    end
  end

  defp run_before_and_refresh(adapter, root, fixture, index) do
    case refresh_handle(adapter, root, fixture, index) do
      {:ok, before, refreshed_index} ->
        Watcher.set_handle(adapter, refreshed_index)

        refreshed =
          try do
            resolve(adapter, refreshed_index, fixture.after)
          catch
            kind, reason ->
              close_registered(adapter, refreshed_index)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        case close_registered(adapter, refreshed_index) do
          :ok ->
            {:ok, before, refreshed}

          {:error, reason} ->
            {:error, reason, phase(before, :before) ++ phase(refreshed, :refreshed)}
        end

      {:error, reason, before} ->
        _ = close_registered(adapter, index)
        {:error, reason, phase(before, :before)}
    end
  end

  defp refresh_handle(adapter, root, fixture, index) do
    before = resolve(adapter, index, fixture.before)
    changes = [fixture.rename.change]

    with :ok <- Workspace.rename(root, fixture),
         {:ok, refreshed_index} <- callback(adapter, :refresh, [index, changes]) do
      {:ok, before, refreshed_index}
    else
      {:error, reason} -> {:error, reason, before}
    end
  catch
    kind, reason ->
      _ = close_registered(adapter, index)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp run_rebuild(adapter, root, fixture, before, refreshed) do
    collected = phase(before, :before) ++ phase(refreshed, :refreshed)

    case callback(adapter, :index, [root]) do
      {:ok, rebuilt_index} ->
        Watcher.set_handle(adapter, rebuilt_index)

        rebuilt =
          try do
            resolve(adapter, rebuilt_index, fixture.after)
          catch
            kind, reason ->
              _ = close_registered(adapter, rebuilt_index)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        case close_registered(adapter, rebuilt_index) do
          :ok -> report(fixture.name, before, refreshed, rebuilt)
          {:error, reason} -> failed(fixture.name, reason, collected ++ phase(rebuilt, :rebuilt))
        end

      {:error, reason} ->
        failed(fixture.name, reason, collected)
    end
  end

  defp close_registered(adapter, index) do
    result = close(adapter, index)
    if result == :ok, do: Watcher.clear_handle()
    result
  end

  defp normalize([], _left, ids), do: {:ok, ids |> Enum.uniq() |> Enum.sort()}

  defp normalize([id | rest], left, ids)
       when left > 0 and is_binary(id) and byte_size(id) in 1..@max_symbol_bytes do
    if String.valid?(id) and not String.contains?(id, ["\n", "\r", "\0", "\e"]),
      do: normalize(rest, left - 1, [id | ids]),
      else: :error
  end

  defp normalize(_other, _left, _ids), do: :error

  defp result(test_case, error) do
    Map.merge(test_case, %{
      status: :failed,
      actual: nil,
      missing: nil,
      unexpected: nil,
      error: error
    })
  end

  defp report(name, before, refreshed, rebuilt) do
    comparable? = Enum.all?(refreshed ++ rebuilt, &is_nil(&1.error))
    equal? = comparable? and Enum.map(refreshed, & &1.actual) == Enum.map(rebuilt, & &1.actual)
    cases = phase(before, :before) ++ phase(refreshed, :refreshed) ++ phase(rebuilt, :rebuilt)
    passed? = equal? and Enum.all?(cases, &(&1.status == :passed))

    %{
      name: name,
      status: if(passed?, do: :passed, else: :failed),
      incremental_matches_rebuild: equal?,
      cases: cases
    }
  end

  defp failed(name, reason, cases) do
    %{
      name: name,
      status: :failed,
      error: reason,
      incremental_matches_rebuild: nil,
      cases: cases
    }
  end

  defp phase(rows, phase), do: Enum.map(rows, &Map.put(&1, :phase, phase))

  defp ratio(0, 0), do: 1.0
  defp ratio(matched, missed), do: matched / (matched + missed)
end
