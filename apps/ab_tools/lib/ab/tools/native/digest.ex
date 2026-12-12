defmodule AB.Tools.Native.Digest do
  @moduledoc """
  Compact structural output distiller for noisy build and test logs (#154).

  Strips ANSI escape sequences, collapses consecutive duplicate lines, and
  prioritizes error/failure/warning lines with original line numbers so large
  command outputs stay within LLM context budgets.
  """

  @ansi_regex ~r/\x1b\[[0-9;?]*[a-zA-Z]/
  @priority_regex ~r/(?:error|fail|failed|failure|exception|traceback|panic|fatal|warning|assert|exit code|exited with)/i

  @doc """
  Distills `text` into at most `max_bytes` of high-signal output.
  Returns `{distilled_binary, truncated?}`.
  """
  @spec condense(String.t(), pos_integer()) :: {String.t(), boolean()}
  def condense(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 do
    cleaned = Regex.replace(@ansi_regex, text, "")

    if byte_size(cleaned) <= max_bytes do
      {cleaned, false}
    else
      lines =
        cleaned
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing(&1, "\r"))

      collapsed = collapse_duplicates(lines)
      joined = Enum.join(collapsed, "\n")

      if byte_size(joined) <= max_bytes do
        {joined, true}
      else
        {build_structural_digest(lines, max_bytes), true}
      end
    end
  end

  defp collapse_duplicates(lines) do
    lines
    |> Enum.chunk_by(& &1)
    |> Enum.map(fn
      [single] -> single
      [first | rest] -> "#{first} (x#{length(rest) + 1})"
    end)
  end

  defp build_structural_digest(lines, max_bytes) do
    total = length(lines)
    indexed = Enum.with_index(lines, 1)

    head = Enum.take(indexed, 12)
    tail = Enum.take(indexed, -20)

    important =
      indexed
      |> Enum.filter(fn {line, _idx} -> Regex.match?(@priority_regex, line) end)
      |> Enum.take(60)

    selected =
      (head ++ important ++ tail)
      |> Enum.uniq_by(&elem(&1, 1))
      |> Enum.sort_by(&elem(&1, 1))

    header = "[digest: #{total} lines -> #{length(selected)} key lines]"

    body =
      selected
      |> Enum.map(fn {line, idx} -> "L#{idx}: #{line}" end)
      |> Enum.join("\n")

    result = header <> "\n" <> body

    if byte_size(result) <= max_bytes do
      result
    else
      binary_part(result, 0, max_bytes) |> trim_invalid_utf8()
    end
  end

  defp trim_invalid_utf8(bin) do
    if String.valid?(bin),
      do: bin,
      else:
        if(byte_size(bin) <= 1,
          do: "",
          else: trim_invalid_utf8(binary_part(bin, 0, byte_size(bin) - 1))
        )
  end
end
