defmodule AB.Factory.Portfolio do
  @moduledoc """
  BEAM-native multi-harness portfolio execution engine (#138).

  Supports two strategies across heterogeneous `AB.Harness` workers
  (`ab_freehand`, `ab_native`, `opencode`, `pi`, `ms_freehand`, `claude_code`,
  `codex`, `agy`):

    * `:cascade` (cost-optimal): Runs Wave 1 worker -> runs `verify_fun`. Only
      if Wave 1 fails verification does Wave 2 launch with a compact Failure
      Proof Brief.
    * `:race` (latency-optimal): Spawns all candidate workers concurrently in
      isolated worktrees; the first worker whose `verify_fun` passes wins
      immediately, and all remaining workers are cancelled via `AB.Harness.cancel/1`.
  """

  alias AB.Observe.Telemetry

  @type candidate :: %{
          required(:id) => String.t(),
          required(:harness) => String.t() | atom(),
          required(:worktree) => String.t(),
          optional(:config) => map(),
          optional(:timeout_ms) => pos_integer()
        }

  @type verify_fun :: (candidate(), term() -> {:ok, map()} | {:error, String.t()})
  @type run_fun :: (candidate(), String.t() -> {:ok, term()} | {:error, term()})

  @doc """
  Runs a `:cascade` portfolio across `candidates` in order, stopping on the
  first candidate whose `verify_fun` returns `{:ok, proof_meta}`.
  """
  @spec cascade(String.t(), [candidate()], verify_fun(), keyword()) ::
          {:ok, %{winner: candidate(), result: term(), proof: map(), attempts: pos_integer()}}
          | {:error, {:all_candidates_failed, [map()]}}
  def cascade(task, candidates, verify_fun, opts \\ [])
      when is_binary(task) and is_list(candidates) and is_function(verify_fun, 2) do
    run_fun = Keyword.get(opts, :run_fun, &default_run/2)
    started = System.monotonic_time()
    do_cascade(task, candidates, verify_fun, run_fun, nil, [], started)
  end

  @doc """
  Runs a `:race` portfolio concurrently across `candidates`. The first candidate
  that passes `verify_fun` wins immediately; remaining candidates are cancelled
  and killed cleanly.
  """
  @spec race(String.t(), [candidate()], verify_fun(), keyword()) ::
          {:ok,
           %{winner: candidate(), result: term(), proof: map(), cancelled: non_neg_integer()}}
          | {:error, {:all_candidates_failed, [map()]}}
  def race(task, candidates, verify_fun, opts \\ [])
      when is_binary(task) and is_list(candidates) and is_function(verify_fun, 2) do
    run_fun = Keyword.get(opts, :run_fun, &default_run/2)
    cancel_fun = Keyword.get(opts, :cancel_fun, fn _cand -> :ok end)
    timeout_ms = Keyword.get(opts, :timeout_ms, 300_000)
    started = System.monotonic_time()
    parent = self()

    tasks =
      Enum.map(candidates, fn cand ->
        ref = make_ref()

        pid =
          Task.Supervisor.async_nolink(AB.Factory.PortfolioTasks, fn ->
            Process.set_label({:ab_portfolio_racer, cand.id})
            outcome = run_and_verify(cand, task, run_fun, verify_fun)
            send(parent, {:portfolio_done, ref, cand, outcome})
            outcome
          end)

        {ref, cand, pid}
      end)

    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_race(tasks, [], deadline, cancel_fun, started)
  end

  defp do_cascade(_task, [], _verify_fun, _run_fun, _prev_err, failures, _started) do
    {:error, {:all_candidates_failed, Enum.reverse(failures)}}
  end

  defp do_cascade(task, [cand | rest], verify_fun, run_fun, prev_err, failures, started) do
    effective_task =
      if is_binary(prev_err) and prev_err != "" do
        Telemetry.execute(
          [:ab, :factory, :portfolio, :escalate],
          %{attempt: length(failures) + 1},
          %{harness: to_string(cand.harness), candidate_id: cand.id}
        )

        task <> "\n\n[Prior attempt failed verification: #{String.slice(prev_err, 0, 600)}]"
      else
        task
      end

    case run_and_verify(cand, effective_task, run_fun, verify_fun) do
      {:ok, result, proof} ->
        Telemetry.execute(
          [:ab, :factory, :portfolio, :winner],
          %{duration: Telemetry.duration_since(started), attempts: length(failures) + 1},
          %{strategy: :cascade, winner_harness: to_string(cand.harness)}
        )

        {:ok, %{winner: cand, result: result, proof: proof, attempts: length(failures) + 1}}

      {:error, reason} ->
        failure = %{candidate_id: cand.id, harness: cand.harness, reason: reason}

        do_cascade(
          task,
          rest,
          verify_fun,
          run_fun,
          to_string(reason),
          [failure | failures],
          started
        )
    end
  end

  defp await_race([], failures, _deadline, _cancel_fun, _started) do
    {:error, {:all_candidates_failed, Enum.reverse(failures)}}
  end

  defp await_race(pending, failures, deadline, cancel_fun, started) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:portfolio_done, ref, cand, {:ok, result, proof}} ->
        losers = Enum.reject(pending, fn {r, _, _} -> r == ref end)

        Enum.each(losers, fn {_r, loser_cand, task} ->
          safe_cancel(cancel_fun, loser_cand)
          Task.shutdown(task, :brutal_kill)
        end)

        Telemetry.execute(
          [:ab, :factory, :portfolio, :winner],
          %{duration: Telemetry.duration_since(started), cancelled_losers: length(losers)},
          %{strategy: :race, winner_harness: to_string(cand.harness)}
        )

        {:ok, %{winner: cand, result: result, proof: proof, cancelled: length(losers)}}

      {:portfolio_done, ref, cand, {:error, reason}} ->
        rest = Enum.reject(pending, fn {r, _, _} -> r == ref end)
        failure = %{candidate_id: cand.id, harness: cand.harness, reason: reason}
        await_race(rest, [failure | failures], deadline, cancel_fun, started)
    after
      remaining ->
        Enum.each(pending, fn {_r, cand, task} ->
          safe_cancel(cancel_fun, cand)
          Task.shutdown(task, :brutal_kill)
        end)

        {:error, {:all_candidates_failed, Enum.reverse([%{reason: :race_timeout} | failures])}}
    end
  end

  defp run_and_verify(cand, task, run_fun, verify_fun) do
    case run_fun.(cand, task) do
      {:ok, result} ->
        case verify_fun.(cand, result) do
          {:ok, proof} -> {:ok, result, proof}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp default_run(cand, task) do
    brief = %{
      task: task,
      worktree: cand.worktree,
      timeout_ms: Map.get(cand, :timeout_ms, 300_000),
      config: Map.get(cand, :config, %{})
    }

    AB.Harness.run(cand.harness, brief)
  end

  defp safe_cancel(fun, cand) do
    fun.(cand)
  rescue
    _ -> :ok
  end
end
