defmodule AB.Team.Verdict do
  @moduledoc """
  Typed team verdict bound to candidate SHA, frozen plan hash, verification
  receipt, and `AB.Factory.Gate` policy version (Rung 18).

  Converts directly into the review evidence map accepted by
  `AB.Factory.Gate.evaluate/5` so a team verdict IS gate evidence.
  """

  alias AB.Factory.Gate
  alias AB.Workspace.Receipt

  @type decision :: :approve | :reject | :held_for_owner

  @type t :: %__MODULE__{
          run_id: String.t(),
          head: String.t(),
          plan_hash: String.t(),
          policy: pos_integer(),
          decision: decision(),
          receipt: Receipt.t() | nil,
          task_outcomes: %{String.t() => map()},
          open_blockers: non_neg_integer(),
          summary: String.t()
        }

  @enforce_keys [:run_id, :head, :plan_hash, :policy, :decision]
  defstruct [
    :run_id,
    :head,
    :plan_hash,
    :policy,
    :decision,
    :receipt,
    task_outcomes: %{},
    open_blockers: 0,
    summary: ""
  ]

  @doc """
  Converts a team verdict into the exact review map accepted by `AB.Factory.Gate.evaluate/5`.
  """
  @spec to_gate_review(t()) :: map()
  def to_gate_review(%__MODULE__{} = v) do
    %{
      "verdict" => Atom.to_string(v.decision),
      "head" => v.head,
      "policy" => v.policy,
      "team_run_id" => v.run_id,
      "plan_hash" => v.plan_hash
    }
  end

  @doc """
  Evaluates `AB.Factory.Gate.evaluate/5` directly using this team verdict as gate evidence.
  """
  @spec evaluate_gate(t(), String.t(), String.t() | nil) ::
          {:ok, :ready_to_merge | :held_for_owner} | {:error, term()}
  def evaluate_gate(%__MODULE__{receipt: receipt} = v, tier, owner_head \\ nil) do
    Gate.evaluate(tier, v.head, receipt, to_gate_review(v), owner_head)
  end
end
