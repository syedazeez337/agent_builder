defmodule AB.Tools.Native.Hashline do
  @moduledoc """
  Content-hashed line anchors (`line:hh| content`) for zero-drift, token-efficient
  file reads and edits (#136).

  Each 1-based line is tagged with a 2-character lowercase hex hash derived from
  the line content. Edits reference immutable `line:hh` anchors instead of
  echoing verbatim old code blocks, eliminating whitespace-mismatch retries while
  still rejecting stale edits atomically when file contents changed.
  """

  @type anchor :: {pos_integer(), String.t()}

  @doc "Computes a deterministic 2-char lowercase hex content hash for one line."
  @spec line_hash(String.t()) :: String.t()
  def line_hash(line) when is_binary(line) do
    trimmed = String.trim_trailing(line, "\r")
    <<byte, _::binary>> = :crypto.hash(:sha256, trimmed)
    byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
  end

  @doc "Formats a list of lines starting at `start_line` with `line:hh| content` prefixes."
  @spec format_lines([String.t()], pos_integer()) :: String.t()
  def format_lines(lines, start_line \\ 1)
      when is_list(lines) and is_integer(start_line) and start_line >= 1 do
    lines
    |> Enum.with_index(start_line)
    |> Enum.map_join("\n", fn {line, idx} ->
      "#{idx}:#{line_hash(line)}| #{line}"
    end)
  end

  @doc "Parses an anchor string like `\"11:a3\"` into `{:ok, {11, \"a3\"}}`."
  @spec parse_anchor(term()) :: {:ok, anchor()} | {:error, :invalid_anchor}
  def parse_anchor(str) when is_binary(str) do
    case Regex.run(~r/\A([1-9]\d*):([0-9a-f]{2})\z/, String.downcase(String.trim(str))) do
      [_, line_s, hash] -> {:ok, {String.to_integer(line_s), hash}}
      _ -> {:error, :invalid_anchor}
    end
  end

  def parse_anchor(_), do: {:error, :invalid_anchor}

  @doc """
  Replaces the inclusive 1-based line range `[start_anchor..end_anchor]` in `lines`
  with `replacement_lines` after verifying both boundary hashes match current content.
  """
  @spec apply_edit([String.t()], String.t(), String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def apply_edit(lines, start_anchor_str, end_anchor_str, replacement_lines)
      when is_list(lines) and is_list(replacement_lines) do
    total = length(lines)

    with {:ok, {s_line, s_hash}} <- parse_anchor(start_anchor_str),
         {:ok, {e_line, e_hash}} <- parse_anchor(end_anchor_str),
         :ok <- validate_bounds(s_line, e_line, total),
         :ok <- verify_line(lines, s_line, s_hash),
         :ok <- verify_line(lines, e_line, e_hash) do
      prefix = Enum.take(lines, s_line - 1)
      suffix = Enum.drop(lines, e_line)
      {:ok, prefix ++ replacement_lines ++ suffix}
    end
  end

  defp validate_bounds(s, e, total) when s >= 1 and e >= s and e <= total, do: :ok
  defp validate_bounds(s, e, total), do: {:error, {:anchor_out_of_bounds, s, e, total}}

  defp verify_line(lines, line_no, expected_hash) do
    actual_line = Enum.at(lines, line_no - 1)
    actual_hash = line_hash(actual_line)

    if actual_hash == expected_hash do
      :ok
    else
      {:error, {:stale_anchor, line_no, expected_hash, actual_hash}}
    end
  end
end
