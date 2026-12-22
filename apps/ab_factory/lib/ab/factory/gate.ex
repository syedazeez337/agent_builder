defmodule AB.Factory.Gate do
  @moduledoc "Pure merge eligibility rules for an exact candidate and policy revision."

  alias AB.Workspace.Receipt

  @version 1

  @doc "Returns the version recorded with each review."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Requires current approval and verification evidence, plus owner approval for tier C."
  @spec evaluate(String.t(), String.t(), Receipt.t(), map(), String.t() | nil) ::
          {:ok, :ready_to_merge | :held_for_owner} | {:error, term()}
  def evaluate(tier, head, receipt, review, owner_head) when tier in ["A", "B", "C"] do
    case Receipt.validate(receipt, head) do
      :ok ->
        case review do
          %{"verdict" => "approve", "head" => ^head, "policy" => @version} ->
            if tier == "C" and owner_head != head,
              do: {:ok, :held_for_owner},
              else: {:ok, :ready_to_merge}

          _ ->
            {:error, :invalid_review}
        end

      {:error, _} = error ->
        error
    end
  end

  def evaluate(_, _, _, _, _), do: {:error, :invalid_tier}

  @doc "Same as `evaluate/5`, with validation options (for example `require_proof: true`)."
  @spec evaluate(String.t(), String.t(), Receipt.t(), map(), String.t() | nil, keyword()) ::
          {:ok, :ready_to_merge | :held_for_owner} | {:error, term()}
  def evaluate(tier, head, receipt, review, owner_head, opts) when tier in ["A", "B", "C"] do
    case Receipt.validate(receipt, head, opts) do
      :ok ->
        case review do
          %{"verdict" => "approve", "head" => ^head, "policy" => @version} ->
            if tier == "C" and owner_head != head,
              do: {:ok, :held_for_owner},
              else: {:ok, :ready_to_merge}

          _ ->
            {:error, :invalid_review}
        end

      {:error, _} = error ->
        error
    end
  end

  def evaluate(_, _, _, _, _, _), do: {:error, :invalid_tier}
end
