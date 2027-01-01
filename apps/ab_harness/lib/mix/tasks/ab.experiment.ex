defmodule Mix.Tasks.Ab.Experiment do
  @shortdoc "Runs a customizable multi-issue experiment with an attached harness and full observability"
  @moduledoc """
  Runs a batch of real repository issues in isolated git worktrees using any
  attached `AB.Harness` plugin (for example `opencode`, `native`, `claude_code`,
  `codex`, or `agy`), recording full `AB.Observe.Recorder` telemetry traces,
  `AB.Factory.Proof` verification evidence, and `AB.Factory.Retrospective` reports.

  ## Usage

      mix ab.experiment \\
        --repo /path/to/repo \\
        --issues /path/to/issues.json \\
        --harness opencode \\
        --model openrouter/deepseek/deepseek-v4.1-flash-1017 \\
        --check '["pytest","-q"]' \\
        --timeout 300000 \\
        --out /path/to/output_dir

  ## Options

    * `--repo`           Path to local git repository checkout (required)
    * `--issues`         Path to JSON array of issues (required)
    * `--out`            Output directory for traces, proofs, patches, and summary (required)
    * `--harness`        Single harness plugin ID (default: `opencode`)
    * `--model`          Model ID passed to single harness (optional)
    * `--workers`        Comma-separated `harness:model` workers run in parallel
                         (e.g. `native:deepseek/deepseek-v4.1-flash-1017,opencode:openrouter/deepseek/deepseek-v4.1-flash-1017`)
    * `--concurrency`    Max parallel worktrees (default: number of workers)
    * `--variant`        Optional model reasoning variant (optional)
    * `--check`          JSON argv array for verification command (optional)
    * `--timeout`        Per-issue harness timeout in ms (default: `300000`)
    * `--check-timeout`  Verification command timeout in ms (default: `120000`)
    * `--limit`          Optional max number of issues to run from the JSON file
    * `--extra-prompt`   Optional extra instructions appended to every brief
    * `--keep-worktrees` Keep isolated git worktrees after each issue finishes
  """

  use Mix.Task

  alias AB.Factory.Experiment

  @switches [
    repo: :string,
    issues: :string,
    out: :string,
    harness: :string,
    model: :string,
    workers: :string,
    concurrency: :integer,
    variant: :string,
    check: :string,
    timeout: :integer,
    check_timeout: :integer,
    limit: :integer,
    extra_prompt: :string,
    keep_worktrees: :boolean,
    help: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: @switches, aliases: [h: :help])

    cond do
      opts[:help] == true or args == [] ->
        Mix.shell().info(@moduledoc)
        :ok

      invalid != [] ->
        Mix.raise("Invalid options: #{inspect(invalid)}")

      true ->
        do_run(opts)
    end
  end

  defp do_run(opts) do
    Mix.Task.run("app.start")

    repo = opts[:repo] || Mix.raise("--repo is required")
    issues_path = opts[:issues] || Mix.raise("--issues is required")
    out_dir = opts[:out] || Mix.raise("--out is required")

    issues =
      case Experiment.load_issues(issues_path) do
        {:ok, list} ->
          case opts[:limit] do
            n when is_integer(n) and n > 0 -> Enum.take(list, n)
            _ -> list
          end

        {:error, reason} ->
          Mix.raise("Failed to load issues from #{issues_path}: #{inspect(reason)}")
      end

    check =
      case opts[:check] do
        nil ->
          nil

        raw ->
          case JSON.decode(raw) do
            {:ok, argv} when is_list(argv) -> argv
            _ -> Mix.raise("--check must be a JSON array of strings, e.g. '[\"pytest\",\"-q\"]'")
          end
      end

    workers =
      case opts[:workers] do
        nil ->
          nil

        spec ->
          case Experiment.parse_workers(spec) do
            {:ok, list} -> list
            {:error, reason} -> Mix.raise("Invalid --workers spec: #{inspect(reason)}")
          end
      end

    cfg = %{
      repo_path: repo,
      issues: issues,
      out_dir: out_dir,
      harness: opts[:harness] || "opencode",
      model: opts[:model],
      workers: workers,
      concurrency: opts[:concurrency] || if(workers, do: length(workers), else: 1),
      variant: opts[:variant],
      check: check,
      timeout_ms: opts[:timeout] || 300_000,
      check_timeout_ms: opts[:check_timeout] || 120_000,
      extra_prompt: opts[:extra_prompt],
      keep_worktrees: opts[:keep_worktrees] || false
    }

    case Experiment.run(cfg) do
      {:ok, report} ->
        Mix.shell().info(
          "Experiment finished: #{report["total_issues"]} issues -> #{Path.join(out_dir, "summary.md")}"
        )

        :ok

      {:error, reason} ->
        Mix.raise("Experiment failed: #{inspect(reason)}")
    end
  end
end
