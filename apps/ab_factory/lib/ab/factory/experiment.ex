defmodule AB.Factory.Experiment do
  @moduledoc """
  Customizable real-repo batch experiment runner built on `AB.Harness`,
  `AB.Observe.Recorder`, `AB.Factory.Proof`, and `AB.Factory.Retrospective`.

  Supports running one or multiple attached harnesses in parallel (for example
  `native` using OpenRouter + DeepSeek alongside `opencode` using OpenRouter +
  DeepSeek), each in its own isolated git worktree with `run_id`-scoped
  telemetry recording, mechanical proof-of-work verification, and compound
  retrospectives.
  """

  alias AB.Data.ID
  alias AB.Factory.{Exec, Proof, Retrospective}
  alias AB.Harness
  alias AB.Observe.{Recorder, Telemetry}
  alias AB.Platform.Files

  @default_timeout_ms 300_000
  @default_harness "opencode"

  @type issue_spec :: %{
          required(:id) => String.t(),
          required(:title) => String.t(),
          optional(:body) => String.t(),
          optional(:url) => String.t(),
          optional(:labels) => [String.t()]
        }

  @type worker_spec :: %{
          required(:harness) => String.t(),
          optional(:model) => String.t() | nil,
          optional(:variant) => String.t() | nil,
          optional(:provider) => atom() | nil
        }

  @type config :: %{
          required(:repo_path) => String.t(),
          required(:issues) => [issue_spec()],
          required(:out_dir) => String.t(),
          optional(:harness) => String.t() | atom(),
          optional(:model) => String.t() | nil,
          optional(:variant) => String.t() | nil,
          optional(:workers) => [worker_spec()],
          optional(:concurrency) => pos_integer(),
          optional(:check) => [String.t()] | nil,
          optional(:timeout_ms) => pos_integer(),
          optional(:check_timeout_ms) => pos_integer(),
          optional(:extra_prompt) => String.t() | nil,
          optional(:keep_worktrees) => boolean()
        }

  @doc """
  Loads an issue list from a JSON file (GitHub `gh issue list --json number,title,body,url,labels`
  format or custom `[%{id, title, body}]` format).
  """
  @spec load_issues(Path.t()) :: {:ok, [issue_spec()]} | {:error, term()}
  def load_issues(path) when is_binary(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- JSON.decode(raw),
         true <- is_list(decoded) do
      issues = Enum.map(decoded, &normalize_issue/1)
      {:ok, issues}
    else
      false -> {:error, :expected_json_array}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Parses a `--workers` specification string like
  `"native:deepseek/deepseek-v4.1-flash-1017,opencode:openrouter/deepseek/deepseek-v4.1-flash-1017"`
  into a list of worker spec maps.
  """
  @spec parse_workers(String.t()) :: {:ok, [worker_spec()]} | {:error, :invalid_workers}
  def parse_workers(spec) when is_binary(spec) do
    workers =
      spec
      |> String.split(",", trim: true)
      |> Enum.map(fn entry ->
        case String.split(String.trim(entry), ":", parts: 2) do
          [harness, model] when harness != "" ->
            build_worker_spec(String.trim(harness), String.trim(model))

          [harness] when harness != "" ->
            build_worker_spec(String.trim(harness), nil)

          _ ->
            nil
        end
      end)

    if workers != [] and Enum.all?(workers, &is_map/1) do
      {:ok, workers}
    else
      {:error, :invalid_workers}
    end
  end

  @doc """
  Runs the configured batch of issues across workers (optionally in parallel)
  and returns `{:ok, report}`.
  """
  @spec run(config() | keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts) when is_list(opts), do: run(Map.new(opts))

  def run(%{} = cfg) do
    repo_path = Path.expand(Map.fetch!(cfg, :repo_path))
    issues = Map.fetch!(cfg, :issues)
    out_dir = Path.expand(Map.fetch!(cfg, :out_dir))
    check = Map.get(cfg, :check)
    timeout_ms = Map.get(cfg, :timeout_ms, @default_timeout_ms)
    check_timeout_ms = Map.get(cfg, :check_timeout_ms, 120_000)
    extra_prompt = Map.get(cfg, :extra_prompt)
    keep_worktrees = Map.get(cfg, :keep_worktrees, false)

    workers =
      case Map.get(cfg, :workers) do
        [_ | _] = list ->
          list

        _ ->
          harness = to_string(Map.get(cfg, :harness, @default_harness))

          [
            %{
              harness: harness,
              model: Map.get(cfg, :model),
              variant: Map.get(cfg, :variant),
              provider: if(harness == "native", do: :failover, else: nil)
            }
          ]
      end

    concurrency = max(1, min(Map.get(cfg, :concurrency, length(workers)), max(length(issues), 1)))

    with :ok <- ensure_repo(repo_path),
         {:ok, base_head} <- git_head(repo_path),
         :ok <- File.mkdir_p(out_dir) do
      started_at = DateTime.utc_now() |> DateTime.to_iso8601()
      started_ms = System.monotonic_time(:millisecond)

      run_ctx = %{
        repo_path: repo_path,
        base_head: base_head,
        out_dir: out_dir,
        check: check,
        timeout_ms: timeout_ms,
        check_timeout_ms: check_timeout_ms,
        extra_prompt: extra_prompt,
        keep_worktrees: keep_worktrees
      }

      assignments =
        issues
        |> Enum.with_index()
        |> Enum.map(fn {issue, idx} ->
          worker = Enum.at(workers, rem(idx, length(workers)))
          {idx + 1, length(issues), issue, worker}
        end)

      # Serialize JSONL appends via an Agent so parallel workers never interleave lines.
      {:ok, writer} = Agent.start_link(fn -> :ok end)
      jsonl_path = Path.join(out_dir, "results.jsonl")
      task_timeout = timeout_ms + check_timeout_ms + 60_000

      results =
        try do
          assignments
          |> Task.async_stream(
            fn {idx, total, issue, worker} ->
              IO.puts(
                "[ab.experiment] (#{idx}/#{total}) [#{worker.harness}] Starting issue #{issue.id}: #{issue.title}"
              )

              record = run_one(issue, worker, run_ctx)

              Agent.update(writer, fn state ->
                File.write!(jsonl_path, JSON.encode!(record) <> "\n", [:append])
                state
              end)

              IO.puts(
                "[ab.experiment] (#{idx}/#{total}) [#{worker.harness}] Done #{issue.id}: " <>
                  "harness=#{record["harness_status"]} diff=#{record["files_changed"]} files " <>
                  "check=#{record["check_passed"]} wall=#{record["wall_ms"]}ms " <>
                  "tokens=#{record["tokens_in"]}+#{record["tokens_out"]} cost=$#{record["cost_usd"]}"
              )

              record
            end,
            max_concurrency: concurrency,
            ordered: true,
            timeout: task_timeout,
            on_timeout: :kill_task
          )
          |> Enum.zip(assignments)
          |> Enum.map(fn
            {{:ok, record}, _} ->
              record

            {{:exit, reason}, {_idx, _total, issue, worker}} ->
              %{
                "issue_id" => sanitize_id(issue.id),
                "title" => issue.title,
                "url" => issue[:url],
                "harness" => worker[:label] || worker.harness,
                "model" => worker[:model],
                "harness_status" => "task_exit",
                "harness_error" => inspect(reason),
                "files_changed" => 0,
                "insertions" => 0,
                "deletions" => 0,
                "check_passed" => false,
                "check_exit" => "skipped",
                "check_duration_ms" => 0,
                "harness_duration_ms" => 0,
                "wall_ms" => task_timeout,
                "resolved" => false,
                "steps" => 0,
                "tool_calls_total" => 0,
                "tool_errors" => 0,
                "tokens_in" => 0,
                "tokens_out" => 0,
                "tokens_cache_read" => 0,
                "cost_usd" => 0.0
              }
          end)
        after
          Agent.stop(writer)
        end

      total_wall_ms = max(System.monotonic_time(:millisecond) - started_ms, 0)

      report = %{
        "started_at" => started_at,
        "finished_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "repo_path" => repo_path,
        "base_head" => base_head,
        "workers" =>
          Enum.map(workers, fn w -> %{"harness" => w.harness, "model" => w[:model]} end),
        "concurrency" => concurrency,
        "check" => check,
        "total_issues" => length(results),
        "total_wall_ms" => total_wall_ms,
        "results" => results
      }

      summary_md = render_summary(report)
      _ = Files.write(Path.join(out_dir, "summary.md"), summary_md)
      _ = Files.write(Path.join(out_dir, "report.json"), JSON.encode!(report))

      {:ok, report}
    end
  end

  defp run_one(issue, worker, ctx) do
    issue_id = sanitize_id(issue.id)
    run_id = ID.new!()
    worktree_dir = Path.join([ctx.out_dir, "worktrees", issue_id])
    trace_path = Path.join([ctx.out_dir, "telemetry", "#{issue_id}.jsonl"])
    patch_path = Path.join([ctx.out_dir, "patches", "#{issue_id}.diff"])
    proof_path = Path.join([ctx.out_dir, "proof", "#{issue_id}.md"])

    started_ms = System.monotonic_time(:millisecond)

    Telemetry.execute(
      [:ab, :factory, :experiment, :issue, :start],
      %{system_time: System.system_time()},
      %{issue_id: issue_id, run_id: run_id, harness: worker.harness}
    )

    {:ok, recorder} = Recorder.start_link(run_id: run_id, trace_path: trace_path)

    record =
      case create_worktree(ctx.repo_path, ctx.base_head, worktree_dir) do
        {:ok, tree} ->
          try do
            execute_in_worktree(
              issue,
              issue_id,
              run_id,
              worker,
              tree,
              ctx,
              patch_path,
              proof_path
            )
          after
            if not ctx.keep_worktrees do
              _ = remove_worktree(ctx.repo_path, tree)
            end
          end

        {:error, reason} ->
          %{
            "issue_id" => issue_id,
            "title" => issue.title,
            "url" => issue[:url],
            "harness" => worker[:label] || worker.harness,
            "model" => worker[:model],
            "harness_status" => "worktree_failed",
            "harness_error" => inspect(reason),
            "files_changed" => 0,
            "insertions" => 0,
            "deletions" => 0,
            "check_passed" => false,
            "check_exit" => "skipped",
            "check_duration_ms" => 0,
            "harness_duration_ms" => 0,
            "resolved" => false,
            "summary" => nil
          }
      end

    {:ok, obs} = Recorder.stop(recorder)
    wall_ms = max(System.monotonic_time(:millisecond) - started_ms, 0)

    Telemetry.execute(
      [:ab, :factory, :experiment, :issue, :stop],
      %{duration: System.convert_time_unit(wall_ms, :millisecond, :native)},
      %{
        issue_id: issue_id,
        run_id: run_id,
        harness: worker.harness,
        harness_status: record["harness_status"],
        check_passed: record["check_passed"]
      }
    )

    Map.merge(record, %{
      "wall_ms" => wall_ms,
      "steps" => obs.steps,
      "tool_calls_total" => obs.tool_calls_total,
      "tool_calls_by_name" => obs.tool_calls_by_name,
      "tool_errors" => obs.tool_errors,
      "tool_duration_ms_total" => obs.tool_duration_ms_total,
      "telemetry_events" => obs.event_count,
      "dropped_trace_events" => obs.dropped_trace_events,
      "tokens_in" => obs.input_tokens,
      "tokens_out" => obs.output_tokens,
      "tokens_reasoning" => obs.reasoning_tokens,
      "tokens_cache_read" => obs.cache_read_tokens,
      "tokens_cache_write" => obs.cache_write_tokens,
      "cache_hit_ratio" => obs.cache_hit_ratio,
      "cost_usd" => obs.cost_usd,
      "telemetry_errors" => obs.errors
    })
  end

  defp execute_in_worktree(issue, issue_id, run_id, worker, tree, ctx, patch_path, proof_path) do
    task = build_prompt(issue, ctx)

    brief_config =
      %{}
      |> maybe_put(:model, worker[:model])
      |> maybe_put(:variant, worker[:variant])
      |> maybe_put_native_opts(worker, ctx, issue_id)

    brief_attrs = %{
      id: run_id,
      task: task,
      worktree: tree,
      issue_id: issue_id,
      mode: :build,
      timeout_ms: ctx.timeout_ms,
      config: brief_config
    }

    harness_started = System.monotonic_time(:millisecond)
    harness_outcome = Harness.run(worker.harness, brief_attrs)
    harness_ms = max(System.monotonic_time(:millisecond) - harness_started, 0)

    {harness_status, harness_error, summary, malformed_lines, session_id, native_turns} =
      case harness_outcome do
        {:ok, %Harness.Result{} = res} ->
          err_msg =
            case res.error do
              %{"message" => m} -> m
              nil -> nil
              other -> inspect(other)
            end

          rep_summary =
            case res.report do
              %{"summary" => s} when is_binary(s) -> String.slice(s, 0, 800)
              _ -> nil
            end

          {Atom.to_string(res.status), err_msg, rep_summary,
           Map.get(res.metadata, "malformed_lines", 0), res.session_id,
           Map.get(res.metadata, "turns")}

        {:error, reason} ->
          {"error", inspect(reason), nil, 0, nil, nil}
      end

    {files_changed, insertions, deletions} = capture_diff(tree, patch_path)

    {proof, check_passed, check_exit, check_ms} =
      run_proof(issue_id, ctx.base_head, tree, ctx.check, ctx.check_timeout_ms, proof_path)

    phase =
      cond do
        harness_status == "completed" and files_changed > 0 and check_passed -> :completed
        true -> :failed
      end

    retro =
      Retrospective.analyze(
        %{id: issue_id, phase: phase, error: harness_error},
        proof
      )

    _ = Retrospective.save(ctx.out_dir, retro)

    %{
      "issue_id" => issue_id,
      "title" => issue.title,
      "url" => issue[:url],
      "harness" => worker[:label] || worker.harness,
      "model" => worker[:model],
      "session_id" => session_id,
      "harness_status" => harness_status,
      "harness_error" => harness_error,
      "malformed_lines" => malformed_lines,
      "native_turns" => native_turns,
      "harness_duration_ms" => harness_ms,
      "files_changed" => files_changed,
      "insertions" => insertions,
      "deletions" => deletions,
      "check_passed" => check_passed,
      "check_exit" => inspect(check_exit),
      "check_duration_ms" => check_ms,
      "resolved" => phase == :completed,
      "summary" => summary
    }
  end

  defp maybe_put_native_opts(cfg, %{harness: "native"} = worker, ctx, issue_id) do
    agent_home = Path.join([ctx.out_dir, "agent_homes", issue_id])
    _ = File.mkdir_p(agent_home)

    cfg =
      cfg
      |> Map.put(:root, agent_home)
      |> Map.put(:provider, worker[:provider] || :failover)
      |> Map.put(:mode, worker[:agent_mode] || :native)

    case worker[:max_turns] || Map.get(ctx, :max_turns) do
      n when is_integer(n) and n > 0 -> Map.put(cfg, :max_turns, n)
      _ -> cfg
    end
  end

  defp maybe_put_native_opts(cfg, _worker, _ctx, _issue_id), do: cfg

  defp build_worker_spec("freehand", model) do
    %{
      harness: "native",
      label: "ab_freehand",
      agent_mode: :freehand,
      model: model,
      provider: :failover
    }
  end

  defp build_worker_spec("native", model) do
    %{
      harness: "native",
      label: "ab_native",
      agent_mode: :native,
      model: model,
      provider: :failover
    }
  end

  defp build_worker_spec(harness, model) do
    %{harness: harness, label: harness, model: model, provider: nil}
  end

  defp build_prompt(issue, ctx) do
    check_line =
      "Before finishing, run the relevant test suite in this repository and make sure it passes."

    extra =
      if is_binary(ctx.extra_prompt) and String.trim(ctx.extra_prompt) != "" do
        "\nAdditional instructions:\n#{ctx.extra_prompt}\n"
      else
        ""
      end

    """
    Solve the following GitHub issue in this repository.

    Issue ID: #{issue.id}
    Title: #{issue.title}

    Description:
    #{issue[:body] || "(no body provided)"}

    Instructions:
    1. Your current working directory is the isolated repository worktree for this issue. Always inspect and edit files in the current working directory (never cd into a different repository path).
    2. Inspect the relevant code and tests first.
    3. Write or update a focused regression test that reproduces the issue (red/green TDD).
    4. Implement the minimal, clean fix without breaking existing tests.
    5. #{check_line}
    6. Leave your changes in the working tree (do not push or open PRs).
    7. Keep your final summary short and factual: list files changed and test results.
    #{extra}
    """
    |> String.trim()
  end

  defp create_worktree(repo_path, base_head, worktree_dir) do
    _ = File.rm_rf(worktree_dir)
    _ = File.mkdir_p(Path.dirname(worktree_dir))

    with {:ok, git} <- workspace_git(repo_path),
         {:ok, _} <-
           AB.Workspace.Git.success(git, :worktree_add, [
             "worktree",
             "add",
             "--detach",
             worktree_dir,
             base_head
           ]) do
      {:ok, worktree_dir}
    else
      {:error, reason} -> {:error, {:git_worktree_add, reason}}
    end
  end

  defp remove_worktree(repo_path, worktree_dir) do
    case workspace_git(repo_path) do
      {:ok, git} ->
        _ =
          AB.Workspace.Git.run(git, :worktree_remove, [
            "worktree",
            "remove",
            "--force",
            worktree_dir
          ])

      _ ->
        :ok
    end

    _ = File.rm_rf(worktree_dir)
    :ok
  end

  defp workspace_git(repo_path) do
    with {:ok, exe} <- AB.Platform.Executable.resolve("git") do
      {:ok,
       %AB.Workspace.Git{
         executable: exe,
         repo: repo_path,
         clock: AB.Observe.Clock.system(),
         timeout: 30_000
       }}
    end
  end

  defp capture_diff(tree, patch_path) do
    _ = Exec.git(tree, ["add", "-N", "."])

    diff_text =
      case Exec.git(tree, ["diff"]) do
        {:ok, text} -> text
        {:error, _} -> ""
      end

    _ = File.mkdir_p(Path.dirname(patch_path))
    _ = Files.write(patch_path, diff_text)

    case Exec.git(tree, ["diff", "--numstat"]) do
      {:ok, numstat} -> parse_numstat(numstat)
      {:error, _} -> {0, 0, 0}
    end
  end

  defp parse_numstat(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce({0, 0, 0}, fn line, {files, ins, del} ->
      case String.split(line, "\t") do
        [a, d, _path] ->
          {files + 1, ins + parse_int(a), del + parse_int(d)}

        _ ->
          {files, ins, del}
      end
    end)
  end

  defp parse_int(str) do
    case Integer.parse(str) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp run_proof(issue_id, head, tree, check, timeout_ms, proof_path) do
    proof =
      Proof.new(issue_id, head)
      |> Proof.note("Automated verification run for issue `#{issue_id}`.")
      |> Proof.exec("git", ["status", "--short"], cwd: tree, timeout_ms: 15_000)

    case check do
      [program | args] ->
        proof = Proof.exec(proof, program, args, cwd: tree, timeout_ms: timeout_ms)
        _ = Proof.save(proof, proof_path)
        check_entry = List.last(proof.entries)
        {proof, check_entry.exit_status == 0, check_entry.exit_status, check_entry.duration_ms}

      _ ->
        _ = Proof.save(proof, proof_path)
        {proof, true, 0, 0}
    end
  end

  defp ensure_repo(path) do
    if File.dir?(path), do: :ok, else: {:error, {:repo_not_found, path}}
  end

  defp git_head(repo_path) do
    case Exec.git(repo_path, ["rev-parse", "HEAD"]) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      {:error, reason} -> {:error, {:git_head_failed, reason}}
    end
  end

  defp normalize_issue(%{} = raw) do
    id =
      cond do
        is_integer(raw["number"]) -> Integer.to_string(raw["number"])
        is_binary(raw["id"]) -> raw["id"]
        is_integer(raw["id"]) -> Integer.to_string(raw["id"])
        is_binary(raw[:id]) -> raw[:id]
        true -> "issue"
      end

    labels =
      case raw["labels"] || raw[:labels] || [] do
        list when is_list(list) ->
          Enum.map(list, fn
            %{"name" => name} -> name
            name when is_binary(name) -> name
            other -> to_string(other)
          end)

        _ ->
          []
      end

    %{
      id: id,
      title: to_string(raw["title"] || raw[:title] || ""),
      body: to_string(raw["body"] || raw[:body] || ""),
      url: raw["url"] || raw[:url],
      labels: labels
    }
  end

  defp sanitize_id(id) do
    id
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp render_summary(report) do
    results = report["results"]
    total = length(results)
    resolved = Enum.count(results, & &1["resolved"])
    check_ok = Enum.count(results, & &1["check_passed"])
    with_diff = Enum.count(results, &(&1["files_changed"] > 0))
    total_cost = results |> Enum.map(&(&1["cost_usd"] || 0.0)) |> Enum.sum() |> Float.round(6)
    total_in = results |> Enum.map(&(&1["tokens_in"] || 0)) |> Enum.sum()
    total_out = results |> Enum.map(&(&1["tokens_out"] || 0)) |> Enum.sum()
    total_cache_read = results |> Enum.map(&(&1["tokens_cache_read"] || 0)) |> Enum.sum()

    overall_cache =
      if total_in + total_cache_read > 0 do
        Float.round(total_cache_read / (total_in + total_cache_read) * 100.0, 1)
      else
        0.0
      end

    walls = results |> Enum.map(&(&1["wall_ms"] || 0)) |> Enum.sort()
    p50 = percentile(walls, 0.50)
    p95 = percentile(walls, 0.95)
    max_wall = List.last(walls) || 0

    by_harness_rows =
      results
      |> Enum.group_by(&(&1["harness"] || "unknown"))
      |> Enum.sort_by(fn {h, _} -> h end)
      |> Enum.map_join("\n", fn {h, list} ->
        h_res = Enum.count(list, & &1["resolved"])
        h_chk = Enum.count(list, & &1["check_passed"])
        h_diff = Enum.count(list, &(&1["files_changed"] > 0))
        h_walls = list |> Enum.map(&(&1["wall_ms"] || 0)) |> Enum.sort()
        h_cost = list |> Enum.map(&(&1["cost_usd"] || 0.0)) |> Enum.sum() |> Float.round(6)

        h_tok =
          list |> Enum.map(&((&1["tokens_in"] || 0) + (&1["tokens_out"] || 0))) |> Enum.sum()

        "| #{h} | #{length(list)} | #{h_res} | #{h_diff} | #{h_chk} | #{percentile(h_walls, 0.50)} | #{List.last(h_walls) || 0} | #{h_tok} | $#{h_cost} |"
      end)

    rows =
      Enum.map_join(results, "\n", fn r ->
        cache_pct =
          if is_number(r["cache_hit_ratio"]),
            do: "#{Float.round(r["cache_hit_ratio"] * 100, 1)}%",
            else: "n/a"

        steps = r["native_turns"] || r["steps"] || 0

        "| #{r["issue_id"]} | #{r["harness"]} | #{escape_md(String.slice(r["title"] || "", 0, 42))} | #{r["harness_status"]} | #{r["files_changed"]} (+#{r["insertions"]}/-#{r["deletions"]}) | #{r["check_passed"]} | #{r["wall_ms"]} | #{steps} | #{r["tool_calls_total"]} (#{r["tool_errors"]} err) | #{cache_pct} | $#{r["cost_usd"]} |"
      end)

    worst =
      results
      |> Enum.sort_by(fn r ->
        {if(r["resolved"], do: 1, else: 0), -(r["wall_ms"] || 0)}
      end)
      |> Enum.take(5)
      |> Enum.map_join("\n", fn r ->
        "- Issue `#{r["issue_id"]}` [#{r["harness"]}] (#{r["title"]}): resolved=`#{r["resolved"]}`, harness=`#{r["harness_status"]}`, check=`#{r["check_passed"]}`, diff=`#{r["files_changed"]} files`, wall=`#{r["wall_ms"]}ms`, tool_errors=`#{r["tool_errors"]}`, error=`#{r["harness_error"] || "none"}`"
      end)

    """
    # Experiment Summary

    - Repo: `#{report["repo_path"]}` (HEAD `#{String.slice(report["base_head"], 0, 10)}`)
    - Workers: `#{JSON.encode!(report["workers"])}` (concurrency: #{report["concurrency"]})
    - Check: `#{inspect(report["check"])}`
    - Issues: #{total} total, #{resolved} resolved (diff + check passed), #{with_diff} produced diff, #{check_ok} passed check
    - Latency: total #{report["total_wall_ms"]} ms, p50 #{p50} ms, p95 #{p95} ms, max #{max_wall} ms
    - Tokens: #{total_in} input, #{total_out} output, #{total_cache_read} cache_read (#{overall_cache}% cache hit)
    - Total cost: $#{total_cost}

    ## Harness Comparison

    | Harness | Assigned | Resolved | Produced Diff | Check Passed | p50 Wall (ms) | Max Wall (ms) | Total Tokens | Cost |
    | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
    #{by_harness_rows}

    ## Per-Issue Results

    | Issue | Harness | Title | Status | Diff | Check | Wall (ms) | Steps | Tools | Cache | Cost |
    | :--- | :--- | :--- | :--- | :--- | :--- | ---: | ---: | :--- | ---: | ---: |
    #{rows}

    ## Worst Performances

    #{worst}
    """
  end

  defp percentile([], _p), do: 0

  defp percentile(sorted, p) do
    idx = min(length(sorted) - 1, max(0, trunc(Float.ceil(p * length(sorted))) - 1))
    Enum.at(sorted, idx)
  end

  defp escape_md(str), do: String.replace(str, "|", "\\|")
end
