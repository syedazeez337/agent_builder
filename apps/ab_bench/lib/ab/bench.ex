defmodule AB.Bench do
  @moduledoc """
  Runs the explorer workloads against generated repositories and graphs.

  With no index adapter, or an adapter that implements only `open_file/2`, the
  report measures file opening and AB.Graph and marks index accuracy and index
  performance as skipped.
  """

  require Logger

  alias AB.Bench.{Accuracy, Admission, Fixtures, GraphWorkload}
  alias AB.Bench.{Source, State, Targets, Watcher, Worker, Workspace}

  @workspace_timeout 5_000
  @prepare_timeout 45_000
  @fixture_timeout 12_000
  @index_timeout 25_000
  @index_probe_timeout 30_000
  @index_close_timeout 5_000
  @open_timeout 5_000
  @open_warmup 1
  @open_samples 5
  @graph_timeout 9_000
  @cleanup_timeout 12_000
  @max_probe_failures 20
  @svg_length_units ["", "px", "%", "em", "rem", "pt", "cm", "mm", "in", "vw", "vh"]

  @type options :: [adapter: module() | nil, tmp_dir: Path.t()]
  @type report :: map()

  @doc """
  Returns a report with status `:passed`, `:partial` or `:failed`.
  Setup or admission errors return a tagged error. The optional `:tmp_dir`
  is an existing trusted directory for disposable benchmark files.
  """
  @spec run(options()) :: {:ok, report()} | {:error, term()}
  def run(opts \\ []) do
    started = System.monotonic_time()

    result =
      with {:ok, adapter, parent} <- options(opts),
           {:ok, lease} <- Admission.acquire() do
        try do
          run_in_workspace(parent, adapter, lease)
        after
          Admission.release(lease)
        end
      end

    status =
      case result do
        {:ok, %{status: status}} -> status
        {:error, _} -> :error
      end

    Logger.debug("Explorer benchmark finished", rung: 19, status: status)

    :telemetry.execute(
      [:ab, :bench, :run],
      %{duration: System.monotonic_time() - started},
      %{status: status}
    )

    result
  end

  @doc false
  @spec measure_samples(
          map(),
          non_neg_integer(),
          pos_integer(),
          (-> {:ok, term()} | {:error, term()}),
          (term() -> {:ok, map()} | {:error, term(), map()}),
          ((-> term()) -> {non_neg_integer(), term()})
        ) :: map()
  def measure_samples(target, warmup, samples, operation, verify, timer \\ &:timer.tc/1)
      when is_integer(warmup) and warmup >= 0 and is_integer(samples) and samples > 0 do
    case run_warmup(warmup, operation, verify, timer) do
      :ok ->
        run_measured(target, samples, operation, verify, timer)

      {:error, reason, details} ->
        target |> Map.merge(details) |> Map.merge(error(reason)) |> Map.put(:elapsed_us, nil)
    end
  end

  @doc false
  @spec create_registered_workspace(Path.t(), Admission.lease(), Workspace.options()) ::
          {:ok, Path.t()} | {:error, term()}
  def create_registered_workspace(scratch, lease, opts \\ []) do
    case run_worker(:workspace, :create, @workspace_timeout, lease, fn ->
           create_owned_workspace(scratch, lease, opts)
         end) do
      {:ok, ^scratch} ->
        {:ok, scratch}

      {:error, reason} ->
        cleanup_failed_workspace_create(lease, scratch)
        {:error, reason}
    end
  end

  @doc false
  @spec measure_index(Path.t(), module(), map(), Admission.lease(), keyword()) :: map()
  def measure_index(root, adapter, target, lease, opts \\ []) do
    build_timeout = Keyword.get(opts, :build_timeout_ms, @index_timeout)
    probe_timeout = Keyword.get(opts, :probe_timeout_ms, @index_probe_timeout)
    close_timeout = Keyword.get(opts, :close_timeout_ms, @index_close_timeout)
    max_timeout = build_timeout + probe_timeout + close_timeout
    probe_table = :ets.new(:ab_bench_probe_progress, [:set, :public])
    :ets.insert(probe_table, [{:passed, 0}, {:failed, 0}])

    try do
      case run_worker(:index, :scale, build_timeout, lease, [max_timeout_ms: max_timeout], fn ->
             run_index_stage(root, adapter, target, probe_timeout, close_timeout, probe_table)
           end) do
        {:error, reason} ->
          target |> Map.merge(error(reason)) |> Map.put(:elapsed_us, nil)

        {:error, reason, {checkpoint, ended_us}} ->
          index_checkpoint_failure(target, reason, checkpoint, ended_us)

        result ->
          result
      end
    after
      :ets.delete(probe_table)
    end
  end

  defp options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, [:adapter, :tmp_dir]),
         :ok <- validate_adapter(Keyword.get(opts, :adapter)),
         path when is_binary(path) <- Keyword.get_lazy(opts, :tmp_dir, &System.tmp_dir/0) do
      {:ok, Keyword.get(opts, :adapter), path}
    else
      {:error, :invalid_adapter} = error -> error
      _ -> {:error, :invalid_options}
    end
  end

  defp validate_adapter(nil), do: :ok

  defp validate_adapter(adapter) when is_atom(adapter) do
    case Code.ensure_loaded(adapter) do
      {:module, _} ->
        index_exported =
          Enum.count([index: 1, query: 2, refresh: 2], fn {name, arity} ->
            function_exported?(adapter, name, arity)
          end)

        has_open? = function_exported?(adapter, :open_file, 2)

        cond do
          index_exported == 3 -> :ok
          index_exported == 0 and has_open? -> :ok
          true -> {:error, :invalid_adapter}
        end

      {:error, _} ->
        {:error, :invalid_adapter}
    end
  end

  defp validate_adapter(_adapter), do: {:error, :invalid_adapter}

  defp index_adapter?(nil), do: false

  defp index_adapter?(adapter) do
    Enum.all?([index: 1, query: 2, refresh: 2], fn {name, arity} ->
      function_exported?(adapter, name, arity)
    end)
  end

  defp run_in_workspace(parent, adapter, lease) do
    case Workspace.next_path(parent) do
      {:ok, scratch} ->
        case Admission.reserve_workspace(lease, scratch) do
          :ok ->
            run_registered_workspace(scratch, adapter, lease)

          {:error, reason} ->
            {:error, {:workspace, reason}}
        end

      {:error, reason} ->
        {:error, {:workspace, reason}}
    end
  end

  defp run_registered_workspace(scratch, adapter, lease) do
    case create_registered_workspace(scratch, lease) do
      {:ok, ^scratch} ->
        try do
          collect(scratch, adapter, lease)
        catch
          kind, reason ->
            if Watcher.await_lease_cleanups(lease, @cleanup_timeout) == :ok and
                 cleanup(scratch) == :ok do
              Admission.clear_workspace(lease)
            end

            :erlang.raise(kind, reason, __STACKTRACE__)
        else
          report ->
            cleanup =
              case Watcher.await_lease_cleanups(lease, @cleanup_timeout) do
                :ok -> cleanup(scratch)
                {:error, reason} -> {:error, reason}
              end

            if cleanup == :ok, do: Admission.clear_workspace(lease)

            report =
              case cleanup do
                :ok ->
                  Map.put(report, :cleanup, :passed)

                {:error, reason} ->
                  Map.merge(report, %{status: :failed, cleanup: error(reason)})
              end

            {:ok, report}
        end

      {:error, reason} ->
        {:error, {:workspace, reason}}
    end
  end

  defp create_owned_workspace(scratch, lease, opts) do
    case File.lstat(scratch) do
      {:ok, _stat} ->
        {:error, :eexist}

      {:error, :enoent} ->
        if State.begin_workspace_create(lease) do
          case Workspace.create_at(scratch, opts) do
            {:ok, ^scratch} ->
              if State.activate_workspace(lease) do
                {:ok, scratch}
              else
                _ = Workspace.remove_empty(scratch)
                {:error, :worker_unavailable}
              end

            {:error, reason} ->
              if reason == :eexist or match?({:error, :enoent}, File.lstat(scratch)) do
                _ = State.abort_workspace_create(lease)
              end

              {:error, reason}
          end
        else
          {:error, :worker_unavailable}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cleanup_failed_workspace_create(lease, scratch) do
    case State.get_workspace(lease) do
      {_caller, _path, :reserved, _attempts} ->
        Admission.clear_workspace(lease)

      {_caller, _path, status, _attempts} when status in [:creating, :pending_empty_cleanup] ->
        case cleanup_empty(scratch) do
          :ok ->
            Admission.clear_workspace(lease)

          {:error, reason} when reason in [:eexist, :enotempty, :enotdir] ->
            Admission.clear_workspace(lease)

          {:error, _reason} ->
            :ok
        end

      {_caller, _path, _status, _attempts} ->
        if cleanup(scratch) == :ok, do: Admission.clear_workspace(lease)

      nil ->
        :ok
    end
  end

  defp cleanup_empty(scratch) do
    Worker.run(
      :cleanup,
      :fixtures,
      @cleanup_timeout,
      fn -> Workspace.remove_empty(scratch) end,
      pool: AB.Bench.Cleanups,
      watch: false
    )
  end

  defp cleanup(scratch) do
    # AB.Bench.Cleanups sits ahead of Registry in the supervision tree, so
    # cleanup remains bounded by @cleanup_timeout even when Registry/Watcher stop.
    Worker.run(
      :cleanup,
      :fixtures,
      @cleanup_timeout,
      fn -> Workspace.remove(scratch) end,
      pool: AB.Bench.Cleanups,
      watch: false
    )
  end

  defp collect(scratch, adapter, lease) do
    targets = Targets.all()
    index_adapter = if index_adapter?(adapter), do: adapter, else: nil
    accuracy = accuracy(scratch, index_adapter, lease)
    scale = Path.join(scratch, "scale")
    scale_files = if index_adapter, do: Fixtures.scale_files(), else: [Fixtures.open_sample()]

    prepare =
      run_worker(:prepare, :scale, @prepare_timeout, lease, fn ->
        Workspace.write(scale, scale_files)
      end)

    index = index(scale, index_adapter, prepare, targets.index, lease)
    open = open_file(scale, adapter, prepare, targets.open_file, lease)

    graphs =
      for engine <- targets.render_graph.engines do
        graph(engine, targets.render_graph, lease)
      end

    statuses = Enum.map([accuracy, index, open | graphs], & &1.status)

    %{
      version: 1,
      status: overall_status(statuses),
      adapter: if(adapter, do: inspect(adapter)),
      targets: targets,
      accuracy: accuracy,
      timings: %{index: index, open_file: open, render_graph: graphs}
    }
  end

  defp accuracy(_scratch, nil, _lease), do: %{status: :skipped, reason: :index_adapter_required}

  defp accuracy(scratch, adapter, lease) do
    catalog = Fixtures.accuracy()

    fixtures =
      for fixture <- catalog do
        root = Path.join(scratch, fixture.name)

        case run_worker(:accuracy, fixture.name, @fixture_timeout, lease, fn ->
               Accuracy.run(adapter, root, fixture)
             end) do
          {:error, reason} ->
            Map.merge(error(reason), %{
              name: fixture.name,
              incremental_matches_rebuild: nil,
              cases: []
            })

          result ->
            result
        end
      end

    rows =
      Enum.flat_map(fixtures, fn fixture ->
        Enum.map(fixture.cases, &Map.put(&1, :fixture, fixture.name))
      end)

    planned_cases =
      Enum.flat_map(catalog, fn fixture ->
        Enum.map(
          fixture.before,
          &%{fixture: fixture.name, phase: :before, name: &1.name, expected: &1.expected}
        ) ++
          Enum.map(
            fixture.after,
            &%{fixture: fixture.name, phase: :refreshed, name: &1.name, expected: &1.expected}
          ) ++
          Enum.map(
            fixture.after,
            &%{fixture: fixture.name, phase: :rebuilt, name: &1.name, expected: &1.expected}
          )
      end)

    %{
      status: overall_status(Enum.map(fixtures, & &1.status)),
      fixtures: fixtures,
      totals: Accuracy.totals(rows, planned_cases)
    }
  end

  defp index(_root, nil, _prepare, target, _lease) do
    Map.merge(target, %{status: :skipped, reason: :index_adapter_required, elapsed_us: nil})
  end

  defp index(root, adapter, :ok, target, lease) do
    measure_index(root, adapter, target, lease)
  end

  defp index(_root, _adapter, {:error, reason}, target, _lease) do
    target
    |> Map.merge(error(%{kind: :fixture_setup, reason: reason}))
    |> Map.put(:elapsed_us, nil)
  end

  defp run_index_stage(root, adapter, target, probe_timeout, close_timeout, probe_table) do
    {build_us, build_result} = :timer.tc(fn -> Accuracy.callback(adapter, :index, [root]) end)
    measurement = Map.put(target, :elapsed_us, build_us)

    case build_result do
      {:ok, index} ->
        Watcher.set_handle(adapter, index)
        probe_started_us = System.monotonic_time(:microsecond)
        probe_deadline_ms = System.monotonic_time(:millisecond) + probe_timeout
        checkpoint = {:probing, build_us, probe_started_us, probe_table}
        Worker.checkpoint(checkpoint, probe_timeout)

        probe_result =
          try do
            verify_scale_probes(adapter, index, target.files, probe_deadline_ms, probe_table)
          catch
            kind, reason ->
              if Accuracy.close(adapter, index) == :ok, do: Watcher.clear_handle()
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        Worker.checkpoint({:closing, build_us, probe_result}, close_timeout)
        close_result = Accuracy.close(adapter, index)
        if close_result == :ok, do: Watcher.clear_handle()

        finish_index_measurement(measurement, target, build_us, probe_result, close_result)

      {:error, reason} ->
        Map.merge(measurement, error(reason))
    end
  end

  defp finish_index_measurement(measurement, target, build_us, probe_result, close_result) do
    case {probe_result, close_result} do
      {{:ok, details}, :ok} ->
        status =
          if build_us <= target.target_ms * 1_000,
            do: %{status: :passed},
            else: error(:over_target)

        measurement |> Map.merge(details) |> Map.merge(status)

      {{:ok, details}, {:error, reason}} ->
        measurement |> Map.merge(details) |> Map.merge(error(reason))

      {{:error, reason, details}, _close_result} ->
        measurement |> Map.merge(details) |> Map.merge(error(reason))
    end
  end

  defp index_checkpoint_failure(
         target,
         reason,
         {:probing, build_us, started_us, probe_table},
         ended_us
       ) do
    probe_us = max(ended_us - started_us, 0)
    failure = if reason == :timeout, do: :probe_timeout, else: reason
    probes = read_probe_progress(probe_table)

    target
    |> Map.merge(%{elapsed_us: build_us, probe_elapsed_us: probe_us, probes: probes})
    |> Map.merge(error(failure))
  end

  defp index_checkpoint_failure(target, reason, {:closing, build_us, res}, _ended_us) do
    {failure, details} =
      case res do
        {:error, probe_reason, details} ->
          {probe_reason, details}

        {:ok, details} ->
          {if(reason == :timeout, do: :close_timeout, else: reason), details}
      end

    target
    |> Map.put(:elapsed_us, build_us)
    |> Map.merge(details)
    |> Map.merge(error(failure))
  end

  defp read_probe_progress(probe_table) do
    passed = :ets.lookup_element(probe_table, :passed, 2)
    failed = :ets.lookup_element(probe_table, :failed, 2)
    limit = min(failed, @max_probe_failures)

    failures =
      if limit > 0 do
        for idx <- 1..limit, [{_, row}] <- [:ets.lookup(probe_table, {:failure, idx})], do: row
      else
        []
      end

    %{checked: passed + failed, passed: passed, failed: failed, failures: failures}
  end

  defp verify_scale_probes(adapter, index, expected_files, probe_deadline_ms, probe_table) do
    started_us = System.monotonic_time(:microsecond)

    {status, summary} =
      expected_files
      |> Fixtures.scale_probes()
      |> Enum.reduce_while(
        {:ok, %{checked: 0, passed: 0, failed: 0, failures: []}},
        fn probe, {:ok, acc} ->
          if System.monotonic_time(:millisecond) >= probe_deadline_ms do
            {:halt, {:timeout, acc}}
          else
            row = Accuracy.resolve_case(adapter, index, probe)

            next =
              if row.status == :passed do
                _ = :ets.update_counter(probe_table, :passed, {2, 1})
                %{acc | checked: acc.checked + 1, passed: acc.passed + 1}
              else
                next_failed = acc.failed + 1

                failures =
                  if next_failed <= @max_probe_failures do
                    :ets.insert(probe_table, {{:failure, next_failed}, row})
                    [row | acc.failures]
                  else
                    acc.failures
                  end

                _ = :ets.update_counter(probe_table, :failed, {2, 1})
                %{acc | checked: acc.checked + 1, failed: next_failed, failures: failures}
              end

            {:cont, {:ok, next}}
          end
        end
      )

    summary = Map.update!(summary, :failures, &Enum.reverse/1)
    probe_elapsed_us = max(System.monotonic_time(:microsecond) - started_us, 0)
    details = %{probes: summary, probe_elapsed_us: probe_elapsed_us}

    cond do
      status == :timeout ->
        {:error, :probe_timeout, details}

      summary.failed == 0 and summary.checked == expected_files ->
        {:ok, details}

      true ->
        {:error, :index_probe_failed, details}
    end
  end

  defp open_file(root, adapter, prepare, target, lease) do
    reader =
      if adapter && function_exported?(adapter, :open_file, 2), do: adapter, else: Source

    result =
      with_prepared(prepare, :open_file, :scale, @open_timeout, target, lease, fn ->
        {path, expected} = Fixtures.open_sample()

        measure_samples(
          target,
          @open_warmup,
          @open_samples,
          fn -> read_source(reader, root, path) end,
          fn got ->
            if got == expected,
              do: {:ok, %{bytes: byte_size(expected)}},
              else: {:error, :wrong_source, %{}}
          end
        )
      end)

    Map.put(result, :implementation, inspect(reader))
  end

  defp read_source(Source, root, path), do: Source.open_file(root, path)
  defp read_source(reader, root, path), do: Accuracy.callback(reader, :open_file, [root, path])

  defp graph(engine, %{nodes: nodes, target_ms: target_ms}, lease) do
    target = %{engine: engine, nodes: nodes, target_ms: target_ms}

    measure(:render_graph, engine, @graph_timeout, target, lease, fn ->
      with {:ok, graph} <- GraphWorkload.build(engine, nodes) do
        timed(target, fn -> GraphWorkload.render(graph, engine) end, fn {count, svg} ->
          if valid_graph_svg?(count, svg, nodes),
            do: {:ok, %{svg_bytes: byte_size(svg)}},
            else: {:error, :invalid_graph_render, %{}}
        end)
      else
        {:error, _} -> {:error, :graph_setup_failed}
      end
    end)
  end

  @doc false
  @spec valid_graph_svg?(non_neg_integer(), term(), pos_integer()) :: boolean()
  def valid_graph_svg?(count, svg, expected_nodes)
      when is_integer(count) and is_binary(svg) and is_integer(expected_nodes) do
    if count == expected_nodes and String.starts_with?(svg, "<svg ") and
         String.ends_with?(svg, "</svg>\n") and valid_svg_root?(svg) do
      visible =
        svg
        |> then(&Regex.replace(~r/<!--.*?-->/s, &1, ""))
        |> then(&Regex.replace(~r/<defs\b[^>]*>.*?<\/defs>/s, &1, ""))

      hidden? =
        Regex.match?(
          ~r/(?:\b(?:display\s*=\s*["']\s*none\s*["']|visibility\s*=\s*["']\s*hidden\s*["']|opacity\s*=\s*["']\s*0(?:\.0+)?\s*["']|fill-opacity\s*=\s*["']\s*0(?:\.0+)?\s*["'])|\bdisplay\s*:\s*none(?:\s*!important)?\b|\bvisibility\s*:\s*hidden(?:\s*!important)?\b|\b(?:fill-)?opacity\s*:\s*0(?:\.0+)?(?:\s*!important)?(?:\s*[;}"']|$))/i,
          visible
        )

      ids =
        Regex.scan(~r/<g class="ab-graph-node" data-node-id="([^"]+)"/, visible,
          capture: :all_but_first
        )
        |> List.flatten()

      rects =
        Regex.scan(~r/<rect\b[^>]*\sclass="ab-graph-node-rect(?:\s[^"]*)?"[^>]*>/, visible)
        |> List.flatten()

      not hidden? and
        String.contains?(visible, ~s(<g class="ab-graph-nodes">)) and
        length(ids) == expected_nodes and
        MapSet.size(MapSet.new(ids)) == expected_nodes and
        length(rects) == expected_nodes and
        Enum.all?(rects, &positive_svg_rect?/1)
    else
      false
    end
  end

  def valid_graph_svg?(_count, _svg, _expected_nodes), do: false

  defp valid_svg_root?(svg) do
    case Regex.run(~r/\A<svg\b[^>]*>/, svg) do
      [root_tag] ->
        positive_svg_viewbox?(root_tag) and
          optional_positive_svg_dimension?(root_tag, ~r/\swidth=["']([^"']+)["']/) and
          optional_positive_svg_dimension?(root_tag, ~r/\sheight=["']([^"']+)["']/) and
          not zero_css_dimension?(root_tag)

      _ ->
        false
    end
  end

  defp positive_svg_viewbox?(root_tag) do
    case Regex.scan(~r/\sviewBox=["']([^"']+)["']/, root_tag, capture: :all_but_first) do
      [[raw]] ->
        case String.split(String.trim(raw), ~r/[\s,]+/, trim: true) do
          [min_x, min_y, width, height] ->
            with {_x, ""} <- Float.parse(min_x),
                 {_y, ""} <- Float.parse(min_y),
                 {w, ""} <- Float.parse(width),
                 {h, ""} <- Float.parse(height) do
              w > 0.0 and h > 0.0
            else
              _ -> false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp optional_positive_svg_dimension?(root_tag, pattern) do
    case Regex.scan(pattern, root_tag, capture: :all_but_first) do
      [] -> true
      [[raw]] -> positive_svg_length?(raw)
      _ -> false
    end
  end

  defp positive_svg_length?(raw) do
    case Float.parse(String.trim(raw)) do
      {value, unit} when value > 0.0 -> String.downcase(unit) in @svg_length_units
      _ -> false
    end
  end

  defp positive_svg_rect?(rect_tag) do
    positive_svg_dimension?(rect_tag, ~r/\swidth=["']([^"']+)["']/) and
      positive_svg_dimension?(rect_tag, ~r/\sheight=["']([^"']+)["']/) and
      not zero_css_dimension?(rect_tag)
  end

  defp zero_css_dimension?(tag) do
    Regex.match?(
      ~r/(?<![a-z-])(?:width|height)\s*:\s*(?:0(?:\.0+)?|-[0-9.]+)(?:\s*[a-z%]*)?(?:\s*!important)?(?:\s*[;"']|$)/i,
      tag
    )
  end

  defp positive_svg_dimension?(rect_tag, pattern) do
    case Regex.scan(pattern, rect_tag, capture: :all_but_first) do
      [[raw]] ->
        case Float.parse(String.trim(raw)) do
          {value, ""} -> value > 0.0
          _ -> false
        end

      _ ->
        false
    end
  end

  defp with_prepared(:ok, stage, name, timeout, target, lease, operation) do
    measure(stage, name, timeout, target, lease, operation)
  end

  defp with_prepared({:error, reason}, _stage, _name, _timeout, target, _lease, _operation) do
    target
    |> Map.merge(error(%{kind: :fixture_setup, reason: reason}))
    |> Map.put(:elapsed_us, nil)
  end

  defp measure(stage, name, timeout, target, lease, operation) do
    case run_worker(stage, name, timeout, lease, operation) do
      {:error, reason} -> target |> Map.merge(error(reason)) |> Map.put(:elapsed_us, nil)
      result -> result
    end
  end

  defp run_worker(stage, name, timeout, lease, operation) do
    run_worker(stage, name, timeout, lease, [], operation)
  end

  defp run_worker(stage, name, timeout, lease, opts, operation) do
    if Admission.valid_lease?(self(), lease) do
      Worker.run(stage, name, timeout, operation, Keyword.put(opts, :lease, lease))
    else
      {:error, :worker_unavailable}
    end
  end

  defp timed(target, operation, verify) do
    {elapsed_us, result} = :timer.tc(operation)
    measurement = Map.put(target, :elapsed_us, elapsed_us)

    case verify_result(result, verify) do
      {:ok, details} ->
        status =
          if elapsed_us <= target.target_ms * 1_000,
            do: %{status: :passed},
            else: error(:over_target)

        measurement |> Map.merge(details) |> Map.merge(status)

      {:error, reason, details} ->
        measurement |> Map.merge(details) |> Map.merge(error(reason))
    end
  end

  defp run_warmup(0, _operation, _verify, _timer), do: :ok

  defp run_warmup(remaining, operation, verify, timer) do
    {_elapsed_us, result} = timer.(operation)

    case verify_result(result, verify) do
      {:ok, _details} -> run_warmup(remaining - 1, operation, verify, timer)
      {:error, reason, details} -> {:error, reason, details}
    end
  end

  defp run_measured(target, samples, operation, verify, timer) do
    1..samples
    |> Enum.reduce_while({:ok, [], %{}}, fn _index, {:ok, timings, _details} ->
      {elapsed_us, result} = timer.(operation)

      case verify_result(result, verify) do
        {:ok, details} -> {:cont, {:ok, [elapsed_us | timings], details}}
        {:error, reason, details} -> {:halt, {:error, reason, details, elapsed_us}}
      end
    end)
    |> case do
      {:ok, reversed_timings, details} ->
        samples_us = Enum.reverse(reversed_timings)
        median_us = median(samples_us)

        status =
          if median_us <= target.target_ms * 1_000,
            do: %{status: :passed},
            else: error(:over_target)

        target
        |> Map.merge(%{elapsed_us: median_us, samples_us: samples_us})
        |> Map.merge(details)
        |> Map.merge(status)

      {:error, reason, details, elapsed_us} ->
        target
        |> Map.merge(%{elapsed_us: elapsed_us})
        |> Map.merge(details)
        |> Map.merge(error(reason))
    end
  end

  defp verify_result({:ok, value}, verify), do: verify.(value)
  defp verify_result({:error, reason}, _verify), do: {:error, reason, %{}}

  defp median(samples) do
    sorted = Enum.sort(samples)
    Enum.at(sorted, div(length(sorted), 2))
  end

  defp overall_status(statuses) do
    cond do
      :failed in statuses -> :failed
      :skipped in statuses -> :partial
      true -> :passed
    end
  end

  defp error(reason), do: %{status: :failed, error: reason}
end
