defmodule AB.Observe.Chaos do
  @moduledoc """
  Kills random descendants of a supervisor under load and checks that the
  tree converges back to health (weather W1, W8).

      assert {:ok, report} =
               AB.Observe.Chaos.run(sup,
                 kills: 20,
                 load: fn -> MyApp.ping(:timer.seconds(1)) end,
                 check: fn -> MyApp.effects_applied_once?() end
               )

  The run:

  1. Starts `:concurrency` load tasks under `AB.Observe.TaskSupervisor`.
     Each calls `:load` in a loop and counts successes and failures; a raise,
     throw or exit counts as a failure. Tasks inherit the caller in
     `$callers`, so owner-scoped faults apply to them.
  2. `:kills` times, picks a random live descendant (`:include` chooses
     `:workers`, `:supervisors` or `:all`), kills it and waits for it to die.
     With `settle: true` (default) it then waits for convergence before the
     next kill; with `settle: false` kills come back to back.
  3. Waits up to `:deadline_ms` for convergence: the root is alive, every
     child in the tree is a live process (none `:restarting`), and `:check`,
     if given, returns `:ok` or `true`.
  4. Checks for unexpected supervisor restarts. Grouped strategies may
     also restart siblings of a killed child. If the root exceeds its
     intensity it dies, and the run reports `{:root_down, reason}`.

  The victim sequence is reproducible from `:seed`, which the report
  carries. Supervision calls use `:call_timeout` (default 1000 ms).

  Set `:strategies` to a map from supervisor paths to restart strategies to
  override detection. Paths contain child IDs from the root, and `[]` is the
  root itself. For example, pass `strategies: %{[] => :one_for_all}`.
  If a required strategy cannot be read or recognized, the run stops before
  any kills with `{:strategy_unavailable, path, reason}` in `report.failure`.

  ## Telemetry

  * `[:ab, :observe, :chaos, :kill]` with `%{count: 1}` and metadata
    `:path` (child ids from the root) and `:type`.
  * `[:ab, :observe, :chaos, :run]` with `%{duration: native, kills: n}`
    and metadata `:converged` and `:seed`.
  """

  alias AB.Observe.Chaos.Report
  alias AB.Observe.Telemetry

  @poll_ms 5
  @strategies [:one_for_one, :one_for_all, :rest_for_one, :simple_one_for_one]

  @type include :: :workers | :supervisors | :all
  @type options :: [
          kills: non_neg_integer(),
          load: (-> term()) | nil,
          concurrency: pos_integer(),
          check: (-> :ok | true | term()) | nil,
          include: include(),
          settle: boolean(),
          seed: integer(),
          deadline_ms: pos_integer(),
          call_timeout: pos_integer(),
          strategies: %{optional([term()]) => :supervisor.strategy()}
        ]

  @doc """
  Runs chaos against `supervisor` and returns `{:ok, report}` when the tree
  converged or `{:error, report}` with `report.failure` set.

  Raises `ArgumentError` for invalid options.
  """
  @spec run(Supervisor.supervisor(), options()) :: {:ok, Report.t()} | {:error, Report.t()}
  def run(supervisor, opts \\ []) do
    opts = options!(opts)
    started = System.monotonic_time()

    report =
      case GenServer.whereis(supervisor) do
        pid when is_pid(pid) -> chaos(pid, opts)
        _ -> %Report{seed: opts[:seed], failure: :noproc}
      end

    Telemetry.execute(
      [:ab, :observe, :chaos, :run],
      %{duration: System.monotonic_time() - started, kills: length(report.kills)},
      %{converged: report.converged?, seed: report.seed}
    )

    if report.converged?, do: {:ok, report}, else: {:error, report}
  end

  defp chaos(root, opts) do
    monitor = Process.monitor(root)
    ctx = %{root: root, monitor: monitor, opts: opts}

    try do
      with {:ok, initial} <- tree(root, opts[:call_timeout]),
           {:ok, groups} <- restart_groups(root, initial, opts) do
        counters = :counters.new(2, [:write_concurrency])
        tasks = start_load(opts, counters)

        report =
          try do
            rand = :rand.seed_s(:exsss, opts[:seed])
            {kills, failure} = kill_loop(ctx, rand, opts[:kills], [])
            finish(ctx, initial, groups, kills, failure)
          after
            Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
          end

        %{
          report
          | load_runs: :counters.get(counters, 1),
            load_failures: :counters.get(counters, 2)
        }
      else
        {:error, {:strategy_unavailable, _, _} = failure} ->
          %Report{seed: opts[:seed], root_alive?: Process.alive?(root), failure: failure}

        {:error, reason} ->
          %Report{seed: opts[:seed], failure: {:tree_unavailable, reason}}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp finish(ctx, initial, groups, kills, failure) do
    report = %Report{seed: ctx.opts[:seed], kills: Enum.reverse(kills)}
    last_kill = System.monotonic_time(:millisecond)

    converged =
      if failure, do: {:error, failure}, else: await_converged(ctx, ctx.opts[:deadline_ms])

    case converged do
      {:ok, final} ->
        exceeded = restarted_supervisors(initial, final, report.kills, groups)
        elapsed = System.monotonic_time(:millisecond) - last_kill

        if exceeded == [] do
          %{report | converged?: true, root_alive?: true, convergence_ms: elapsed}
        else
          %{
            report
            | root_alive?: true,
              intensity_exceeded: exceeded,
              convergence_ms: elapsed,
              failure: {:intensity_exceeded, exceeded}
          }
        end

      {:error, reason} ->
        %{report | root_alive?: Process.alive?(ctx.root), failure: reason}
    end
  end

  defp kill_loop(_ctx, _rand, 0, kills), do: {kills, nil}

  defp kill_loop(ctx, rand, remaining, kills) do
    deadline = deadline(ctx.opts[:deadline_ms])

    case next_kill(ctx, rand, deadline) do
      {:ok, victim, rand} ->
        kills = [victim | kills]

        case settle(ctx) do
          :ok -> kill_loop(ctx, rand, remaining - 1, kills)
          {:error, reason} -> {kills, reason}
        end

      {:attempted, victim, reason} ->
        {[victim | kills], reason}

      {:error, reason} ->
        {kills, reason}
    end
  end

  defp next_kill(ctx, rand, deadline) do
    include = ctx.opts[:include]

    case tree(ctx.root, remaining(ctx, deadline)) do
      {:ok, nodes} ->
        case pick(nodes, include, rand) do
          {:ok, victim, next_rand} ->
            case kill(victim, remaining(ctx, deadline)) do
              :ok -> {:ok, victim, next_rand}
              :gone -> retry_kill(ctx, rand, deadline, :no_candidates)
              {:error, reason} -> {:attempted, victim, reason}
            end

          {:error, :no_candidates} ->
            # A restarting ancestor may temporarily hide matching descendants.
            if Enum.any?(nodes, &(not alive?(&1.pid))),
              do: retry_kill(ctx, rand, deadline, :no_candidates),
              else: {:error, :no_candidates}
        end

      {:error, reason} ->
        retry_kill(ctx, rand, deadline, {:not_converged, reason})
    end
  end

  defp retry_kill(ctx, rand, deadline, reason) do
    case wait_to_poll(ctx, deadline) do
      :retry -> next_kill(ctx, rand, deadline)
      :timeout -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp settle(%{opts: opts} = ctx) do
    if opts[:settle] do
      with {:ok, _} <- await_converged(ctx, opts[:deadline_ms]), do: :ok
    else
      :ok
    end
  end

  defp pick(nodes, include, rand) do
    candidates =
      Enum.filter(nodes, &(is_pid(&1.pid) and alive?(&1.pid) and included?(&1.type, include)))

    case candidates do
      [] ->
        {:error, :no_candidates}

      _ ->
        {index, rand} = :rand.uniform_s(length(candidates), rand)
        {:ok, Enum.at(candidates, index - 1), rand}
    end
  end

  defp included?(_type, :all), do: true
  defp included?(:worker, :workers), do: true
  defp included?(:supervisor, :supervisors), do: true
  defp included?(_type, _include), do: false

  defp kill(%{pid: pid, path: path, type: type}, timeout) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        Telemetry.execute([:ab, :observe, :chaos, :kill], %{count: 1}, %{path: path, type: type})

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        :gone
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        {:error, {:kill_timeout, path}}
    end
  end

  defp await_converged(ctx, deadline_ms), do: poll(ctx, deadline(deadline_ms))

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp remaining(ctx, deadline),
    do: min(ctx.opts[:call_timeout], max(deadline - System.monotonic_time(:millisecond), 0))

  defp poll(ctx, deadline) do
    status =
      with {:ok, nodes} <- tree(ctx.root, remaining(ctx, deadline)),
           :ok <- healthy(nodes),
           :ok <- check(ctx.opts[:check]) do
        {:ok, nodes}
      end

    case status do
      {:ok, nodes} ->
        {:ok, nodes}

      {:error, reason} ->
        case wait_to_poll(ctx, deadline) do
          :retry -> poll(ctx, deadline)
          :timeout -> {:error, {:not_converged, reason}}
          {:error, _} = error -> error
        end
    end
  end

  defp wait_to_poll(%{monitor: monitor}, deadline) do
    wait = min(@poll_ms, max(deadline - System.monotonic_time(:millisecond), 0))

    receive do
      {:DOWN, ^monitor, :process, _pid, down} -> {:error, {:root_down, down}}
    after
      wait -> if System.monotonic_time(:millisecond) < deadline, do: :retry, else: :timeout
    end
  end

  defp healthy(nodes) do
    case Enum.find(nodes, &(not alive?(&1.pid))) do
      nil -> :ok
      node -> {:error, {:unhealthy, node.path, node.pid}}
    end
  end

  defp alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive?(:undefined), do: true
  defp alive?(_restarting), do: false

  defp check(nil), do: :ok

  defp check(fun) do
    case fun.() do
      :ok -> :ok
      true -> :ok
      other -> {:error, {:check_failed, other}}
    end
  catch
    kind, reason -> {:error, {:check_failed, {kind, reason}}}
  end

  defp restarted_supervisors(initial, final, kills, groups) do
    final_pids = Map.new(final, &{&1.path, &1.pid})
    expected = Enum.flat_map(kills, &restart_paths(&1.path, groups))

    for %{type: :supervisor, path: path, pid: pid} <- initial,
        is_pid(pid),
        :undefined not in path,
        not Enum.any?(expected, &List.starts_with?(path, &1)),
        Map.get(final_pids, path) != pid,
        do: path
  end

  defp restart_paths(path, groups) do
    case Map.get(groups, Enum.drop(path, -1)) do
      {:one_for_all, siblings} ->
        siblings

      {:rest_for_one, siblings} ->
        {later, rest} = Enum.split_while(siblings, &(&1 != path))
        if rest == [], do: [path], else: [path | later]

      nil ->
        [path]
    end
  end

  defp restart_groups(root, nodes, opts) do
    supervisors = Map.new([%{path: [], pid: root} | nodes], &{&1.path, &1.pid})
    overrides = opts[:strategies]
    timeout = opts[:call_timeout]

    nodes
    |> Enum.group_by(&Enum.drop(&1.path, -1))
    |> Enum.reduce_while({:ok, %{}}, fn {parent, children}, {:ok, groups} = acc ->
      # Paths through dynamic children can collide and are excluded from intensity reporting.
      if :undefined not in parent and length(children) > 1 and
           Enum.any?(children, &(&1.type == :supervisor)) do
        strategy =
          case Map.fetch(overrides, parent) do
            {:ok, _} = override -> override
            :error -> grouped_strategy(supervisors[parent], timeout)
          end

        case strategy do
          {:ok, strategy} when strategy in [:one_for_all, :rest_for_one] ->
            group = {strategy, Enum.map(children, & &1.path)}
            {:cont, {:ok, Map.put(groups, parent, group)}}

          {:ok, _ungrouped} ->
            {:cont, acc}

          {:error, reason} ->
            {:halt, {:error, {:strategy_unavailable, parent, reason}}}
        end
      else
        {:cont, acc}
      end
    end)
  end

  # OTP exposes children in reverse start order and keeps the strategy in
  # the supervisor state. DynamicSupervisor has no grouped strategy.
  defp grouped_strategy(pid, timeout) do
    case :sys.get_state(pid, timeout) do
      state
      when is_tuple(state) and tuple_size(state) >= 3 and elem(state, 0) == :state and
             elem(state, 2) in @strategies ->
        {:ok, elem(state, 2)}

      %DynamicSupervisor{strategy: :one_for_one} ->
        {:ok, :one_for_one}

      _ ->
        {:error, :unrecognized_state}
    end
  catch
    :exit, reason -> {:error, exit_reason(reason)}
    :error, _reason -> {:error, :state_read_failed}
  end

  defp tree(sup, timeout), do: tree(sup, [], timeout)

  defp tree(sup, path, timeout) do
    with {:ok, children} <- which_children(sup, timeout) do
      Enum.reduce_while(children, {:ok, []}, fn {id, pid, type, _modules}, {:ok, acc} ->
        node = %{path: path ++ [id], pid: pid, type: type}

        if type == :supervisor and is_pid(pid) and alive?(pid) do
          case tree(pid, node.path, timeout) do
            {:ok, nested} -> {:cont, {:ok, acc ++ [node | nested]}}
            error -> {:halt, error}
          end
        else
          {:cont, {:ok, acc ++ [node]}}
        end
      end)
    end
  end

  # Supervisor.which_children/1 waits forever; chaos needs a bound.
  defp which_children(sup, timeout) do
    {:ok, GenServer.call(sup, :which_children, timeout)}
  catch
    :exit, reason -> {:error, {:which_children, sup, exit_reason(reason)}}
  end

  defp exit_reason({reason, {GenServer, :call, _}}), do: reason
  defp exit_reason({reason, {:sys, :get_state, _}}), do: reason
  defp exit_reason(reason), do: reason

  defp start_load(opts, counters) do
    case opts[:load] do
      nil ->
        []

      load ->
        for worker <- 1..opts[:concurrency] do
          Task.Supervisor.async_nolink(AB.Observe.TaskSupervisor, fn ->
            AB.Observe.Label.set(:chaos_load, worker)
            load_loop(load, counters)
          end)
        end
    end
  end

  defp load_loop(load, counters) do
    try do
      load.()
      :counters.add(counters, 1, 1)
    catch
      _kind, _reason -> :counters.add(counters, 2, 1)
    end

    load_loop(load, counters)
  end

  defp options!(opts) do
    opts =
      Keyword.validate!(opts,
        kills: 10,
        load: nil,
        concurrency: 1,
        check: nil,
        include: :workers,
        settle: true,
        seed: nil,
        deadline_ms: 5_000,
        call_timeout: 1_000,
        strategies: %{}
      )

    checks = [
      kills: &(is_integer(&1) and &1 >= 0),
      load: &(is_nil(&1) or is_function(&1, 0)),
      concurrency: &(is_integer(&1) and &1 > 0),
      check: &(is_nil(&1) or is_function(&1, 0)),
      include: &(&1 in [:workers, :supervisors, :all]),
      settle: &is_boolean/1,
      seed: &(is_nil(&1) or is_integer(&1)),
      deadline_ms: &(is_integer(&1) and &1 > 0),
      call_timeout: &(is_integer(&1) and &1 > 0),
      strategies: &valid_strategies?/1
    ]

    for {key, valid?} <- checks, not valid?.(opts[key]) do
      raise ArgumentError, "invalid chaos option #{inspect(key)}: #{inspect(opts[key])}"
    end

    Keyword.update!(opts, :seed, &(&1 || System.unique_integer([:positive])))
  end

  defp valid_strategies?(strategies) when is_map(strategies) and not is_struct(strategies) do
    Enum.all?(strategies, fn
      {path, strategy} when length(path) >= 0 -> strategy in @strategies
      _ -> false
    end)
  end

  defp valid_strategies?(_strategies), do: false
end
