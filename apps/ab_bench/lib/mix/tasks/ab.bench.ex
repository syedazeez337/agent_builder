defmodule Mix.Tasks.Ab.Bench do
  use Mix.Task

  @shortdoc "Measures explorer accuracy and latency on local fixtures"
  @moduledoc """
  Runs the explorer benchmark from the umbrella root.

      mix ab.bench
      mix ab.bench --json
      mix ab.bench --adapter MyExplorer.BenchAdapter --json
      mix ab.bench --json --enforce-targets

  The adapter must be a compiled module from an app loaded by Mix. The
  default run reports a partial result and checks source opening and graph
  rendering. Compile first when piping JSON to avoid Mix compiler output
  before the report.

  Timing targets are not enforced by default, so slow runners do not fail
  when workloads succeed over budget. Pass `--enforce-targets` to exit with
  status 1 when any workload exceeds its latency target. Accuracy,
  verification, timeout and cleanup failures always exit with status 1.

  With `--json`, the task suppresses benchmark logs and redirects stdout from
  benchmark workers and their child processes to stderr so stdout stays a
  single JSON object. Output from processes the adapter started outside the
  benchmark (for example its own GenServers) is the adapter's responsibility.
  """

  @requirements ["app.start"]

  @log_filter_id :ab_bench_task_log_filter

  alias AB.Bench.{Report, State}

  @impl Mix.Task
  @doc "Runs the benchmark and prints the requested report format."
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, remaining, invalid} =
      OptionParser.parse(args,
        strict: [
          json: [:boolean, :keep],
          adapter: [:string, :keep],
          enforce_targets: [:boolean, :keep]
        ]
      )

    if remaining != [] or invalid != [] or
         length(opts) != length(Keyword.keys(opts) |> Enum.uniq()) do
      Mix.raise("usage: mix ab.bench [--json] [--adapter Module] [--enforce-targets]")
    end

    adapter = find_adapter(opts[:adapter])
    json? = opts[:json] == true
    enforce_targets? = opts[:enforce_targets] == true
    redirect_gl = if json?, do: Process.whereis(:standard_error), else: nil

    outcome =
      with_scoped_logger(redirect_gl, fn ->
        case run_with_group_leader(redirect_gl, fn -> AB.Bench.run(adapter: adapter) end) do
          {:ok, report} ->
            Mix.shell().info(if json?, do: encode(report), else: Report.text(report))
            {:ok, report}

          {:error, reason} ->
            {:error, reason}
        end
      end)

    case outcome do
      {:ok, report} ->
        if failed_report?(report, enforce_targets?) do
          Mix.raise("Explorer benchmark failed.")
        else
          :ok
        end

      {:error, reason} ->
        Mix.raise("Explorer benchmark could not run (#{inspect(reason)}).")
    end
  end

  @doc false
  @spec filter_log_event(map(), term()) :: :stop | :ignore
  def filter_log_event(log_event, _extra) do
    case State.get_quiet_logger() do
      {_token, task_pid, gl_pid} ->
        if bench_log_event?(log_event, task_pid, gl_pid), do: :stop, else: :ignore

      nil ->
        :ignore
    end
  rescue
    _ -> :ignore
  end

  defp with_scoped_logger(gl_pid, fun) do
    token = make_ref()
    State.put_quiet_logger(token, self(), gl_pid)
    _ = :logger.add_primary_filter(@log_filter_id, {&__MODULE__.filter_log_event/2, :ok})

    try do
      fun.()
    after
      Logger.flush()
      State.clear_quiet_logger(token)

      if is_nil(State.get_quiet_logger()) do
        _ = :logger.remove_primary_filter(@log_filter_id)
      end
    end
  end

  defp run_with_group_leader(gl_pid, fun) when is_pid(gl_pid) do
    original_gl = Process.group_leader()
    Process.group_leader(self(), gl_pid)

    try do
      fun.()
    after
      Process.group_leader(self(), original_gl)
    end
  end

  defp run_with_group_leader(_gl_pid, fun), do: fun.()

  defp bench_log_event?(%{meta: meta}, task_pid, gl_pid) when is_map(meta) do
    Map.get(meta, :pid) == task_pid or
      Map.get(meta, :rung) == 19 or
      (is_pid(gl_pid) and Map.get(meta, :gl) == gl_pid) or
      bench_mfa?(Map.get(meta, :mfa))
  end

  defp bench_log_event?(_log_event, _task_pid, _gl_pid), do: false

  defp bench_mfa?({mod, _fun, _arity}) when is_atom(mod) do
    mod == AB.Bench or String.starts_with?(Atom.to_string(mod), "Elixir.AB.Bench.")
  end

  defp bench_mfa?(_mfa), do: false

  defp encode(report) do
    case Report.json(report) do
      {:ok, json} -> json
      {:error, _} -> Mix.raise("Explorer benchmark report could not be encoded.")
    end
  end

  defp find_adapter(nil), do: nil

  defp find_adapter(name) do
    candidates =
      if String.starts_with?(name, "Elixir."), do: [name], else: ["Elixir." <> name, name]

    Enum.find_value(candidates, &find_loaded_module/1) ||
      Mix.raise("Explorer benchmark adapter is not a module in a loaded application.")
  end

  defp find_loaded_module(name) do
    case existing_atom(name) do
      {:ok, mod} ->
        Enum.find_value(Application.loaded_applications(), fn {app, _, _} ->
          if mod in (Application.spec(app, :modules) || []), do: mod
        end)

      :error ->
        nil
    end
  end

  defp failed_report?(%{status: :failed}, true), do: true
  defp failed_report?(%{status: _other}, true), do: false

  defp failed_report?(report, false) do
    report.cleanup != :passed or
      report.accuracy.status == :failed or
      Enum.any?(timing_entries(report), &non_target_failure?/1)
  end

  defp timing_entries(%{timings: %{index: index, open_file: open_file, render_graph: graphs}}) do
    [index, open_file | graphs]
  end

  defp non_target_failure?(%{status: :failed, error: :over_target}), do: false
  defp non_target_failure?(%{status: :failed}), do: true
  defp non_target_failure?(_entry), do: false

  defp existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end
end
