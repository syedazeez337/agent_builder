defmodule AB.Workspace.Receipt do
  @moduledoc """
  A verifier's report for an immutable candidate commit.

  The verifier supplies the checks and their aggregate result. The receipt
  records wall time in milliseconds since the Unix epoch. Callers should
  only accept receipts from their trusted verification workflow.
  """

  alias AB.Observe.Clock
  alias AB.Workspace.Git.Parser

  @enforce_keys [:commit, :checks, :result, :time]
  defstruct [:commit, :checks, :result, :time]

  @type t :: %__MODULE__{
          commit: String.t(),
          checks: [String.t(), ...],
          result: :passed | :failed,
          time: integer()
        }

  @doc "Builds a receipt for the exact commit the verifier checked."
  @spec new(term(), term(), term(), Clock.t()) :: {:ok, t()} | {:error, :invalid_receipt}
  def new(commit, checks, result, clock \\ Clock.system()) do
    receipt = %__MODULE__{
      commit: commit,
      checks: checks,
      result: result,
      time: Clock.system_time(clock)
    }

    if valid?(receipt), do: {:ok, receipt}, else: {:error, :invalid_receipt}
  end

  @doc "Accepts a passing receipt only for the supplied commit."
  @spec validate(term(), term()) ::
          :ok | {:error, :invalid_receipt | :receipt_commit_mismatch | :verification_failed}
  def validate(%__MODULE__{commit: receipt_commit, result: result} = receipt, commit) do
    cond do
      not valid?(receipt) or not Parser.oid?(commit) -> {:error, :invalid_receipt}
      receipt_commit != commit -> {:error, :receipt_commit_mismatch}
      result != :passed -> {:error, :verification_failed}
      true -> :ok
    end
  end

  def validate(_receipt, _commit), do: {:error, :invalid_receipt}

  defp valid?(%__MODULE__{commit: commit, checks: checks, result: result, time: time})
       when length(checks) in 1..64 and result in [:passed, :failed] and is_integer(time) do
    Parser.oid?(commit) and valid_checks?(checks)
  end

  defp valid?(_receipt), do: false

  defp valid_checks?([]), do: true

  defp valid_checks?([check | rest]) do
    is_binary(check) and byte_size(check) >= 1 and byte_size(check) <= 256 and
      valid_utf8_no_null?(check) and valid_checks?(rest)
  end

  defp valid_utf8_no_null?(<<>>), do: true
  defp valid_utf8_no_null?(<<c::utf8, rest::binary>>) when c != 0, do: valid_utf8_no_null?(rest)
  defp valid_utf8_no_null?(_), do: false
end
