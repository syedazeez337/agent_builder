defmodule AB.Factory.Retrospective do
  @moduledoc """
  Automated compound engineering retrospective generator (#125).

  Inspects completed, failed, or owner-held factory runs (and optional
  proof-of-work records) to extract friction points, concrete lessons, and
  human-reviewable proposals for updating `AGENTS.md`, skills, or tool contracts.
  """

  alias AB.Factory.Proof
  alias AB.Platform.Files

  @type proposal :: %{
          target: String.t(),
          rationale: String.t(),
          suggested_rule: String.t()
        }

  @type t :: %{
          schema_version: pos_integer(),
          issue_id: String.t(),
          phase: atom(),
          outcome: :succeeded | :failed | :held_for_owner | :in_progress,
          friction_points: [String.t()],
          lessons: [String.t()],
          proposed_rule_updates: [proposal()],
          generated_at: String.t()
        }

  @doc """
  Builds a structured retrospective report from an issue map/struct and optional
  `AB.Factory.Proof` record.
  """
  @spec analyze(map(), Proof.t() | nil) :: t()
  def analyze(issue, proof \\ nil) when is_map(issue) do
    issue_id = to_string(Map.get(issue, :id) || Map.get(issue, "id") || "unknown")
    phase = Map.get(issue, :phase) || Map.get(issue, "phase") || :unknown
    error = Map.get(issue, :error) || Map.get(issue, "error")
    tier = Map.get(issue, :tier) || Map.get(issue, "tier")

    outcome =
      cond do
        phase in [:merged, :completed, "merged", "completed"] -> :succeeded
        phase in [:held_for_owner, "held_for_owner"] -> :held_for_owner
        phase in [:failed, :rejected, "failed", "rejected"] or not is_nil(error) -> :failed
        true -> :in_progress
      end

    {frictions, lessons, proposals} =
      {[], [], []}
      |> check_proof(proof)
      |> check_error(error)
      |> check_owner_hold(outcome, tier)

    %{
      schema_version: 1,
      issue_id: issue_id,
      phase: if(is_atom(phase), do: phase, else: :unknown),
      outcome: outcome,
      friction_points: Enum.reverse(frictions),
      lessons: Enum.reverse(lessons),
      proposed_rule_updates: Enum.reverse(proposals),
      generated_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @doc "Renders a retrospective as human-reviewable Markdown."
  @spec to_markdown(t()) :: String.t()
  def to_markdown(retro) when is_map(retro) do
    frictions =
      case retro.friction_points do
        [] -> "- None recorded."
        list -> Enum.map_join(list, "\n", &"- #{&1}")
      end

    lessons =
      case retro.lessons do
        [] -> "- Run completed cleanly with no corrective actions required."
        list -> Enum.map_join(list, "\n", &"- #{&1}")
      end

    proposals =
      case retro.proposed_rule_updates do
        [] ->
          "- No instruction changes proposed."

        list ->
          Enum.map_join(list, "\n", fn p ->
            "- **#{p.target}**: #{p.suggested_rule} *(Why: #{p.rationale})*"
          end)
      end

    """
    # Compound Retrospective: #{retro.issue_id}

    - Outcome: `#{retro.outcome}` (phase: `#{retro.phase}`)
    - Generated at: `#{retro.generated_at}`

    ## Friction Points
    #{frictions}

    ## Lessons
    #{lessons}

    ## Proposed Rule Updates (Requires Human Approval)
    #{proposals}
    """
  end

  @doc "Persists both JSON and Markdown retrospective artifacts under `root/retrospectives/`."
  @spec save(Path.t(), t()) :: {:ok, %{json: String.t(), markdown: String.t()}} | {:error, term()}
  def save(root, retro) when is_binary(root) and is_map(retro) do
    dir = Path.join(root, "retrospectives")
    json_path = Path.join(dir, "#{retro.issue_id}.json")
    md_path = Path.join(dir, "#{retro.issue_id}.md")

    with :ok <- File.mkdir_p(dir),
         {:ok, _} <- Files.write(json_path, JSON.encode!(retro)),
         {:ok, _} <- Files.write(md_path, to_markdown(retro)) do
      {:ok, %{json: json_path, markdown: md_path}}
    end
  end

  defp check_proof(acc, nil), do: acc

  defp check_proof({f, l, p}, %Proof{entries: entries}) do
    failed_execs = Enum.filter(entries, &(&1.kind == :exec and &1.exit_status != 0))

    if failed_execs == [] do
      {f, l, p}
    else
      cmds = Enum.map_join(failed_execs, ", ", &Enum.join(&1.command, " "))

      {
        ["Verification command(s) failed in proof-of-work: #{cmds}" | f],
        [
          "Run verification commands locally before requesting review and fix failures with red/green TDD."
          | l
        ],
        [
          %{
            target: "AGENTS.md",
            rationale: "Failed verification check(s): #{cmds}",
            suggested_rule:
              "Require passing `#{cmds}` before opening a PR or requesting cross-family review."
          }
          | p
        ]
      }
    end
  end

  defp check_error(acc, nil), do: acc

  defp check_error({f, l, p}, error) do
    reason = inspect(error)

    {
      ["Run terminated with error: #{reason}" | f],
      [
        "Inspect durable journal for #{reason} and add a regression test covering this failure mode."
        | l
      ],
      [
        %{
          target: "skills/factory-runbook",
          rationale: "Encountered runtime error #{reason}",
          suggested_rule: "Add preflight guard or retry policy for #{reason}."
        }
        | p
      ]
    }
  end

  defp check_owner_hold({f, l, p}, :held_for_owner, tier) do
    {
      ["Run paused at owner hold (tier #{tier || "unknown"})." | f],
      [
        "Confirm whether tier #{tier || "unknown"} criteria are appropriately scoped or need clearer evidence."
        | l
      ],
      p
    }
  end

  defp check_owner_hold(acc, _outcome, _tier), do: acc
end
