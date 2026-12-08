defmodule AB.Team.Objection do
  @moduledoc """
  Typed worker objection raised during coordination or plan acknowledgement (Rung 18).

  Blocker objections return the `:gen_statem` from `:coordinate` or `:acknowledge`
  to `:plan` for revision, strictly bounded by `max_objection_rounds`.
  """

  @type severity :: :blocker | :concern
  @type status :: :open | :resolved | :overruled

  @type t :: %__MODULE__{
          id: String.t(),
          worker: String.t(),
          phase: atom(),
          severity: severity(),
          reason: String.t(),
          target_task_id: String.t() | nil,
          proposed_resolution: String.t() | nil,
          status: status(),
          resolution_note: String.t() | nil
        }

  @enforce_keys [:id, :worker, :phase, :severity, :reason]
  defstruct [
    :id,
    :worker,
    :phase,
    :severity,
    :reason,
    :target_task_id,
    :proposed_resolution,
    status: :open,
    resolution_note: nil
  ]

  @doc "Builds a validated objection struct."
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    worker = Map.get(attrs, :worker)
    phase = Map.get(attrs, :phase, :coordinate)
    severity = Map.get(attrs, :severity, :blocker)
    reason = Map.get(attrs, :reason)

    cond do
      not is_binary(worker) or worker == "" ->
        {:error, :invalid_worker}

      severity not in [:blocker, :concern] ->
        {:error, :invalid_severity}

      not is_binary(reason) or String.trim(reason) == "" ->
        {:error, :empty_reason}

      true ->
        id =
          Map.get(
            attrs,
            :id,
            "obj-#{System.unique_integer([:positive, :monotonic])}"
          )

        {:ok,
         %__MODULE__{
           id: id,
           worker: worker,
           phase: phase,
           severity: severity,
           reason: String.trim(reason),
           target_task_id: Map.get(attrs, :target_task_id),
           proposed_resolution: Map.get(attrs, :proposed_resolution)
         }}
    end
  end
end
