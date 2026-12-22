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
  defstruct [:commit, :checks, :result, :time, :proof]

  @type proof_entry :: %{
          required(String.t()) => term()
        }

  @type proof :: %{
          required(String.t()) => term()
        }

  @type t :: %__MODULE__{
          commit: String.t(),
          checks: [String.t(), ...],
          result: :passed | :failed,
          time: integer(),
          proof: proof() | nil
        }

  @doc "Builds a receipt for the exact commit the verifier checked."
  @spec new(term(), term(), term(), Clock.t()) :: {:ok, t()} | {:error, :invalid_receipt}
  def new(commit, checks, result, clock \\ Clock.system()) do
    receipt = %__MODULE__{
      commit: commit,
      checks: checks,
      result: result,
      time: Clock.system_time(clock),
      proof: nil
    }

    if valid?(receipt), do: {:ok, receipt}, else: {:error, :invalid_receipt}
  end

  @doc "Attaches structured, non-empty execution proof to a receipt."
  @spec with_proof(t(), proof()) :: {:ok, t()} | {:error, :invalid_proof}
  def with_proof(%__MODULE__{} = receipt, proof) do
    if valid_proof?(proof) do
      {:ok, %{receipt | proof: proof}}
    else
      {:error, :invalid_proof}
    end
  end

  @doc "Serializes a receipt into a JSON-safe map for durable journals."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = receipt) do
    base = %{
      "commit" => receipt.commit,
      "checks" => receipt.checks,
      "result" => Atom.to_string(receipt.result),
      "time" => receipt.time
    }

    if is_map(receipt.proof), do: Map.put(base, "proof", receipt.proof), else: base
  end

  @doc "Reconstructs a receipt from a persisted journal map."
  @spec from_map(term()) :: t() | nil
  def from_map(%{"commit" => commit, "checks" => checks, "time" => time} = map) do
    result =
      case Map.get(map, "result", "passed") do
        "passed" -> :passed
        "failed" -> :failed
        :passed -> :passed
        :failed -> :failed
        _ -> :invalid
      end

    %__MODULE__{
      commit: commit,
      checks: checks,
      result: result,
      time: time,
      proof: Map.get(map, "proof")
    }
  end

  def from_map(_), do: nil

  @doc "Accepts a passing receipt only for the supplied commit. Pass `require_proof: true` to enforce non-empty proof."
  @spec validate(term(), term(), keyword()) ::
          :ok
          | {:error,
             :invalid_receipt | :receipt_commit_mismatch | :verification_failed | :missing_proof}
  def validate(receipt, commit, opts \\ [])

  def validate(
        %__MODULE__{commit: receipt_commit, result: result, proof: proof} = receipt,
        commit,
        opts
      ) do
    require_proof = require_proof?(opts)

    cond do
      not valid?(receipt) or not Parser.oid?(commit) -> {:error, :invalid_receipt}
      receipt_commit != commit -> {:error, :receipt_commit_mismatch}
      result != :passed -> {:error, :verification_failed}
      require_proof and not valid_proof?(proof) -> {:error, :missing_proof}
      true -> :ok
    end
  end

  def validate(_receipt, _commit, _opts), do: {:error, :invalid_receipt}

  @doc "Checks whether a proof map contains non-empty passing execution entries and a SHA-256 digest."
  @spec valid_proof?(term()) :: boolean()
  def valid_proof?(%{"digest" => digest, "entries" => [_ | _] = entries})
      when is_binary(digest) and byte_size(digest) == 64 do
    hex_lower?(digest) and
      length(entries) <= 64 and
      valid_proof_entries?(entries)
  end

  def valid_proof?(_), do: false

  defp require_proof?([{:require_proof, value} | _]), do: value == true
  defp require_proof?([_ | rest]), do: require_proof?(rest)
  defp require_proof?(_), do: false

  defp hex_lower?(<<>>), do: true

  defp hex_lower?(<<c, rest::binary>>)
       when (c >= ?0 and c <= ?9) or (c >= ?a and c <= ?f),
       do: hex_lower?(rest)

  defp hex_lower?(_), do: false

  defp valid_proof_entries?([]), do: true

  defp valid_proof_entries?([entry | rest]),
    do: valid_proof_entry?(entry) and valid_proof_entries?(rest)

  defp valid_proof_entry?(%{
         "command" => [_ | _] = cmd,
         "exit_status" => 0,
         "duration_ms" => duration,
         "output" => output
       })
       when is_integer(duration) and duration >= 0 and is_binary(output) do
    valid_proof_cmd?(cmd) and valid_utf8?(output)
  end

  defp valid_proof_entry?(_), do: false

  defp valid_proof_cmd?([]), do: true

  defp valid_proof_cmd?([arg | rest]) do
    is_binary(arg) and byte_size(arg) >= 1 and byte_size(arg) <= 256 and
      valid_utf8_no_null?(arg) and valid_proof_cmd?(rest)
  end

  defp valid_utf8?(<<>>), do: true
  defp valid_utf8?(<<_c::utf8, rest::binary>>), do: valid_utf8?(rest)
  defp valid_utf8?(_), do: false

  defp valid?(%__MODULE__{
         commit: commit,
         checks: checks,
         result: result,
         time: time,
         proof: proof
       })
       when length(checks) in 1..64 and result in [:passed, :failed] and is_integer(time) do
    Parser.oid?(commit) and valid_checks?(checks) and (is_nil(proof) or valid_proof?(proof))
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
