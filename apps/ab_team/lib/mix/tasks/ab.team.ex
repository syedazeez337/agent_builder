defmodule Mix.Tasks.Ab.Team do
  @shortdoc "Inspects and manages headless Team Runtime runs (Rung 18)"
  @moduledoc """
  CLI for the Agent Builder Team Runtime (Milestone 3, Rung 18).

  ## Usage

      mix ab.team --help
      mix ab.team status --root PATH --run RUN_ID

  ## Commands

    * `status`  - Prints the persisted phase, frozen plan hash, task statuses,
                  objections, and verdict for a team run in JSON format.

  ## Flags

    * `--root PATH`    Repository root containing `.ab_team/` (default: `.`)
    * `--run RUN_ID`   Team run identifier (required for `status`)
    * `--help`, `-h`   Prints this usage guide

  ## Exit codes

    * `0` - Command succeeded
    * `1` - Invalid arguments or run not found
  """

  use Mix.Task

  alias AB.Team.Store

  @impl Mix.Task
  def run(args) do
    if args == [] or "--help" in args or "-h" in args do
      Mix.shell().info(@moduledoc)
    else
      case args do
        ["status" | rest] ->
          run_status(rest)

        _ ->
          Mix.shell().error("Unknown command. Run `mix ab.team --help` for usage.")
          Mix.raise("invalid ab.team invocation")
      end
    end
  end

  defp run_status(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: [root: :string, run: :string])
    root = Keyword.get(opts, :root, ".")
    run_id = Keyword.get(opts, :run)

    if is_nil(run_id) or run_id == "" do
      Mix.shell().error("Missing required --run RUN_ID. Run `mix ab.team --help`.")
      Mix.raise("missing --run")
    else
      case Store.load(root, run_id) do
        {:ok, {phase, data}} ->
          payload = %{
            "run_id" => run_id,
            "phase" => Atom.to_string(phase),
            "plan_hash" => data.plan && data.plan.plan_hash,
            "objection_rounds" => data.objection_rounds,
            "tasks" => Map.new(data.task_statuses, fn {k, v} -> {k, Atom.to_string(v)} end),
            "verdict" => data.verdict && Atom.to_string(data.verdict.decision)
          }

          Mix.shell().info(JSON.encode!(payload))

        {:error, reason} ->
          Mix.shell().error("Could not load team run #{run_id}: #{inspect(reason)}")
          Mix.raise("team run not found")
      end
    end
  end
end
