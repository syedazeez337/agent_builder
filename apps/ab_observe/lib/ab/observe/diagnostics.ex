defmodule AB.Observe.Diagnostics do
  @moduledoc """
  Runs diagnostic checks and returns structured results.

  Run the ab.diagnostics Mix task for a text report or pass --json for JSON.

      report = AB.Observe.Diagnostics.run()
      IO.puts(AB.Observe.Diagnostics.format(report))
      JSON.encode!(AB.Observe.Diagnostics.to_map(report))

  Each check (a module implementing `AB.Observe.Diagnostics.Check`) runs
  concurrently in its own task under `AB.Observe.TaskSupervisor`, with a
  heap limit and a timeout. A check that raises, exits, hangs or returns a
  malformed value becomes an `:error` result; the runner itself never fails.

  ## Telemetry

  `[:ab, :observe, :diagnostics, :check]` per check with `%{duration:
  native}` and metadata `:name` and `:status`.
  """

  alias AB.Observe.Diagnostics.{Report, Result}
  alias AB.Observe.Telemetry

  @default_timeout 5_000
  # 8 Mi words is 64 MiB on a 64-bit VM: generous for a check, small for a node.
  @max_heap_words 8 * 1024 * 1024
  @statuses [:ok, :warn, :error]

  @type options :: [timeout: pos_integer(), check_options: keyword()]

  @doc "Returns the built-in checks."
  @spec default_checks() :: [module()]
  def default_checks, do: [AB.Observe.Diagnostics.System]

  @doc """
  Runs `checks` (default `default_checks/0`) and returns a report with one
  result per check, in the given order.

  Options: `:timeout` per check in ms (default 5000), and `:check_options`,
  a keyword list passed to every check's `run/1`.
  """
  @spec run([module()], options()) :: Report.t()
  def run(checks \\ default_checks(), opts \\ []) when is_list(checks) do
    opts = Keyword.validate!(opts, timeout: @default_timeout, check_options: [])
    timeout = opts[:timeout]

    if not (is_integer(timeout) and timeout > 0 and Keyword.keyword?(opts[:check_options])) do
      raise ArgumentError, "invalid diagnostics options: #{inspect(opts)}"
    end

    results = run_checks(checks, opts[:check_options], timeout)

    Enum.each(results, fn result ->
      Telemetry.execute(
        [:ab, :observe, :diagnostics, :check],
        %{duration: System.convert_time_unit(result.duration_ms, :millisecond, :native)},
        %{name: result.name, status: result.status}
      )
    end)

    %Report{status: worst(results), results: results}
  end

  defp run_checks(checks, check_options, timeout) do
    # Keep names already returned by a check whose run/1 is killed or times out.
    names = :ets.new(__MODULE__, [:public])
    logger_level = Logger.get_process_level(self())
    indexed = Enum.with_index(checks)

    try do
      tasks =
        Enum.map(indexed, fn {check, index} ->
          Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
            if logger_level, do: Logger.put_process_level(self(), logger_level)
            execute(check, check_options, names, index)
          end)
        end)

      tasks
      |> Task.yield_many(timeout: timeout, on_timeout: :kill_task)
      |> Enum.zip_with(indexed, fn {_task, outcome}, {check, index} ->
        result(check, outcome, timeout, names, index)
      end)
    after
      :ets.delete(names)
    end
  end

  @doc "Returns a JSON-encodable map of the report."
  @spec to_map(Report.t()) :: map()
  def to_map(%Report{status: status, results: results}) do
    %{
      "status" => Atom.to_string(status),
      "checks" =>
        Enum.map(results, fn result ->
          %{
            "name" => result.name,
            "status" => Atom.to_string(result.status),
            "summary" => result.summary,
            "details" => result.details,
            "duration_ms" => result.duration_ms
          }
        end)
    }
  end

  @doc """
  Formats the report as plain text, one line per check, such as
  `"[ok] system: windows, OTP 29.1.2, Elixir 1.20.5"`.
  """
  @spec format(Report.t()) :: String.t()
  def format(%Report{status: status, results: results}) do
    lines = Enum.map(results, &"[#{&1.status}] #{&1.name}: #{&1.summary}")
    Enum.join(lines ++ ["overall: #{status}"], "\n")
  end

  defp execute(check, check_options, names, index) do
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: true})
    started = System.monotonic_time()
    fallback = module_name(check)
    AB.Observe.Label.set(:diagnostic_check, String.byte_slice(fallback, 0, 128))

    try do
      if implemented?(check) do
        name = checked_name(check.name(), fallback)
        :ets.insert(names, {index, name})
        AB.Observe.Label.set(:diagnostic_check, String.byte_slice(name, 0, 128))
        run_check(check, name, check_options, started)
      else
        failure(check, fallback, "is not a diagnostic check", :not_a_check, elapsed_ms(started))
      end
    catch
      kind, reason -> failure(check, fallback, "crashed", {kind, reason}, elapsed_ms(started))
    end
  end

  defp run_check(check, name, check_options, started) do
    case check.run(check_options) do
      {status, summary, details}
      when status in @statuses and is_binary(summary) and is_map(details) ->
        build(check, name, status, summary, details, elapsed_ms(started))

      other ->
        failure(check, name, "returned an invalid result", other, elapsed_ms(started))
    end
  catch
    kind, reason -> failure(check, name, "crashed", {kind, reason}, elapsed_ms(started))
  end

  defp implemented?(check),
    do:
      is_atom(check) and Code.ensure_loaded?(check) and function_exported?(check, :run, 1) and
        function_exported?(check, :name, 0)

  defp result(_check, {:ok, result}, _timeout, _names, _index), do: result

  defp result(check, {:exit, reason}, _timeout, names, index) do
    # An uncatchable exit leaves no duration measurement from the task.
    failure(check, recorded_name(check, names, index), "crashed", reason, 0)
  end

  defp result(check, nil, timeout, names, index) do
    name = recorded_name(check, names, index)
    failure(check, name, "timed out after #{timeout} ms", :timeout, timeout)
  end

  defp recorded_name(check, names, index) do
    case :ets.lookup(names, index) do
      [{^index, name}] -> name
      [] -> module_name(check)
    end
  end

  defp failure(check, name, summary, reason, duration) do
    details = %{"reason" => inspect(reason, limit: 20, printable_limit: 512, structs: false)}
    build(check, name, :error, "check " <> summary, details, duration)
  end

  defp build(check, name, status, summary, details, duration) do
    %Result{
      check: check,
      name: name,
      status: status,
      summary: summary,
      details: details,
      duration_ms: duration
    }
  end

  defp checked_name(name, fallback) when is_binary(name) do
    if String.valid?(name), do: name, else: fallback
  end

  defp checked_name(_name, fallback), do: fallback

  defp module_name(check), do: inspect(check, limit: 10, printable_limit: 128, structs: false)

  defp elapsed_ms(started),
    do: System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

  defp worst(results) do
    statuses = Enum.map(results, & &1.status)

    cond do
      :error in statuses -> :error
      :warn in statuses -> :warn
      true -> :ok
    end
  end
end
