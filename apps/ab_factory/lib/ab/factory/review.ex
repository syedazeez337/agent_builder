defmodule AB.Factory.Review do
  @moduledoc "Decodes the bounded JSON verdict returned by a reviewer."

  @doc "Accepts an approval or change request with a bounded list of findings."
  @spec decode(term(), [String.t()]) :: {:ok, map()} | {:error, :invalid_verdict}
  def decode(text, secrets) when is_binary(text) and byte_size(text) <= 1_500 do
    with {:ok, %{"verdict" => verdict, "findings" => findings} = raw} <-
           AB.Data.JSON.decode_object(text, max_depth: 4, max_nodes: 16),
         true <- map_size(raw) == 2 and verdict in ["approve", "request_changes"],
         true <- is_list(findings) and length(findings) <= 5,
         true <- Enum.all?(findings, &valid_finding?/1),
         true <- verdict != "request_changes" or findings != [] do
      {:ok, %{raw | "findings" => AB.Tools.Redact.redact(findings, secrets)}}
    else
      _ -> {:error, :invalid_verdict}
    end
  end

  def decode(_, _), do: {:error, :invalid_verdict}

  defp valid_finding?(text),
    do: is_binary(text) and byte_size(text) in 1..240 and not String.contains?(text, <<0>>)
end
