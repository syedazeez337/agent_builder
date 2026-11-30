defmodule AB.Tools.Native.Lines do
  @moduledoc """
  Snapshot hashing, line-preserving redaction, line slicing, and
  line-ending-preserving edits for native file tools.
  """

  alias AB.Data.Hash
  alias AB.Tools.{Context, Redact}

  @max_replace_matches 10_000
  @pem_pattern ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----/

  @typedoc "Detected line ending style."
  @type line_ending :: :crlf | :lf | :mixed | :none

  @doc """
  Computes the canonical `"sha256:<hex>"` snapshot tag for raw file bytes.
  """
  @spec snapshot_tag(binary()) :: String.t()
  def snapshot_tag(bytes) when is_binary(bytes) do
    "sha256:" <> Hash.sha256(bytes)
  end

  @doc """
  Verifies that `bytes` matches the expected `snapshot` tag in constant time.

  Returns `:ok` or `{:error, :stale_snapshot}`.
  """
  @spec verify_snapshot(binary(), term()) :: :ok | {:error, :stale_snapshot}
  def verify_snapshot(bytes, snapshot) when is_binary(bytes) and is_binary(snapshot) do
    case Hash.verify(bytes, snapshot) do
      :ok -> :ok
      {:error, _reason} -> {:error, :stale_snapshot}
    end
  end

  def verify_snapshot(_bytes, _snapshot), do: {:error, :stale_snapshot}

  @doc """
  Returns `true` if `bytes` is valid UTF-8 text with no NUL bytes.
  """
  @spec text_file?(binary()) :: boolean()
  def text_file?(bytes) when is_binary(bytes) do
    String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch
  end

  @doc """
  Redacts secrets across the full file text while preserving the exact line
  count and line endings so line numbers always match the file on disk.

  Multiline PEM private key blocks (and any multiline context credentials) are
  replaced line-by-line with `"[REDACTED]"` before single-line redaction runs.
  """
  @spec redact_preserving_lines(String.t(), Context.t() | [String.t()]) :: String.t()
  def redact_preserving_lines(text, secrets_or_context) when is_binary(text) do
    text
    |> redact_pem_preserving_lines()
    |> redact_multiline_literals(secrets_or_context)
    |> Redact.redact_string(secrets_or_context)
  end

  @doc """
  Detects the line ending convention of `text`.
  """
  @spec detect_line_ending(String.t()) :: line_ending()
  def detect_line_ending(text) when is_binary(text) do
    has_crlf = :binary.match(text, "\r\n") != :nomatch
    without_crlf = if has_crlf, do: String.replace(text, "\r\n", ""), else: text
    has_lf = :binary.match(without_crlf, "\n") != :nomatch

    cond do
      has_crlf and has_lf -> :mixed
      has_crlf -> :crlf
      has_lf -> :lf
      true -> :none
    end
  end

  @doc """
  Returns the preferred newline binary (`"\\r\\n"` or `"\\n"`) for `text`.
  """
  @spec newline_for(String.t()) :: String.t()
  def newline_for(text) when is_binary(text) do
    case detect_line_ending(text) do
      :crlf -> "\r\n"
      _other -> "\n"
    end
  end

  @doc """
  Splits `text` into `{body, ending}` line tuples, preserving exact line endings.

  An empty binary returns `[]`.
  """
  @spec split_lines(String.t()) :: [{String.t(), String.t()}]
  def split_lines(""), do: []

  def split_lines(text) when is_binary(text) do
    do_split(text, 0, 0, byte_size(text), [])
  end

  @doc """
  Slices 1-indexed inclusive lines `start_line..end_line` from `text`.

  Returns `{:ok, %{content: ..., start_line: ..., end_line: ..., total_lines: ...}}`
  or `{:error, :invalid_line_range | :line_out_of_range}`.
  """
  @spec slice(String.t(), pos_integer() | nil, pos_integer() | nil) ::
          {:ok,
           %{
             content: String.t(),
             start_line: non_neg_integer(),
             end_line: non_neg_integer(),
             total_lines: non_neg_integer()
           }}
          | {:error, :invalid_line_range | :line_out_of_range}
  def slice(text, start_line, end_line) when is_binary(text) do
    if is_integer(start_line) and is_integer(end_line) and end_line < start_line do
      {:error, :invalid_line_range}
    else
      lines = split_lines(text)
      total = length(lines)

      cond do
        total == 0 ->
          if is_integer(start_line) and start_line > 1 do
            {:error, :line_out_of_range}
          else
            {:ok, %{content: "", start_line: 0, end_line: 0, total_lines: 0}}
          end

        is_integer(start_line) and start_line > total ->
          {:error, :line_out_of_range}

        true ->
          actual_start = start_line || 1
          actual_end = min(end_line || total, total)

          sliced =
            lines
            |> Enum.slice((actual_start - 1)..(actual_end - 1))
            |> Enum.map(fn {body, ending} -> [body, ending] end)
            |> IO.iodata_to_binary()

          {:ok,
           %{
             content: sliced,
             start_line: actual_start,
             end_line: actual_end,
             total_lines: total
           }}
      end
    end
  end

  @doc """
  Replaces `old_string` with `new_string` in `text`, preserving the file's
  line-ending style (`\\r\\n` vs `\\n`) without splitting CRLF pairs (including
  in mixed-ending files).

  Scans incrementally and stops with `{:error, :file_too_large}` or
  `{:error, :too_many_matches}` before building an unbounded match table.
  """
  @spec replace_string(
          String.t(),
          String.t(),
          String.t(),
          boolean(),
          non_neg_integer() | :infinity
        ) ::
          {:ok, String.t(), pos_integer()}
          | {:error, :not_found | :ambiguous_match | :file_too_large | :too_many_matches}
  def replace_string(text, old_string, new_string, replace_all?, max_bytes \\ :infinity)
      when is_binary(text) and is_binary(old_string) and byte_size(old_string) > 0 and
             is_binary(new_string) and is_boolean(replace_all?) do
    nl = newline_for(text)
    normalized_new = normalize_newlines(new_string, nl)

    case resolve_search_target(text, old_string, nl) do
      nil ->
        {:error, :not_found}

      matched ->
        delta = byte_size(normalized_new) - byte_size(matched)

        case scan_matches_bounded(text, matched, replace_all?, delta, max_bytes) do
          {:ok, [], 0} ->
            {:error, :not_found}

          {:ok, matches, count} ->
            {:ok, apply_matches(text, matches, normalized_new), count}

          {:error, _reason} = error ->
            error
        end
    end
  end

  @doc """
  Replaces 1-indexed inclusive lines `start_line..end_line` in `text` with
  `new_string`, preserving the file's line-ending style.

  Rejects with `{:error, :file_too_large}` before allocating if the projected
  output exceeds `max_bytes`.
  """
  @spec replace_line_range(
          String.t(),
          pos_integer(),
          pos_integer(),
          String.t(),
          non_neg_integer() | :infinity
        ) ::
          {:ok, String.t(), pos_integer()} | {:error, :invalid_line_range | :file_too_large}
  def replace_line_range(text, start_line, end_line, new_string, max_bytes \\ :infinity)
      when is_binary(text) and is_integer(start_line) and is_integer(end_line) and
             is_binary(new_string) do
    lines = split_lines(text)
    total = length(lines)

    if start_line < 1 or end_line < start_line or end_line > total do
      {:error, :invalid_line_range}
    else
      nl = newline_for(text)
      before_lines = Enum.take(lines, start_line - 1)
      replaced_lines = Enum.slice(lines, (start_line - 1)..(end_line - 1))
      after_lines = Enum.drop(lines, end_line)

      {_last_body, last_ending} = List.last(replaced_lines)
      replacement_text = format_range_replacement(new_string, nl, last_ending, after_lines != [])

      replaced_size =
        Enum.reduce(replaced_lines, 0, fn {b, e}, acc -> acc + byte_size(b) + byte_size(e) end)

      projected_size = byte_size(text) - replaced_size + byte_size(replacement_text)

      if exceeds_limit?(projected_size, max_bytes) do
        {:error, :file_too_large}
      else
        updated =
          IO.iodata_to_binary([
            Enum.map(before_lines, fn {b, e} -> [b, e] end),
            replacement_text,
            Enum.map(after_lines, fn {b, e} -> [b, e] end)
          ])

        {:ok, updated, 1}
      end
    end
  end

  @doc """
  Normalizes all line endings in `text` to `target_nl` (`"\\r\\n"` or `"\\n"`).
  """
  @spec normalize_newlines(String.t(), String.t()) :: String.t()
  def normalize_newlines(text, "\r\n") do
    text
    |> String.replace("\r\n", "\n")
    |> String.replace("\n", "\r\n")
  end

  def normalize_newlines(text, "\n") do
    String.replace(text, "\r\n", "\n")
  end

  defp redact_pem_preserving_lines(text) do
    Regex.replace(@pem_pattern, text, &replace_block_preserving_lines/1)
  end

  defp redact_multiline_literals(text, %Context{} = context) do
    redact_multiline_literals(text, Context.credential_values(context))
  end

  defp redact_multiline_literals(text, secrets) when is_list(secrets) do
    Enum.reduce(secrets, text, fn secret, acc ->
      if is_binary(secret) and String.contains?(secret, "\n") do
        String.replace(acc, secret, replace_block_preserving_lines(secret))
      else
        acc
      end
    end)
  end

  defp redact_multiline_literals(text, _other), do: text

  defp replace_block_preserving_lines(block) do
    placeholder = Redact.replacement()

    block
    |> split_lines()
    |> Enum.map(fn {_body, ending} -> [placeholder, ending] end)
    |> IO.iodata_to_binary()
  end

  defp resolve_search_target(text, old_string, "\r\n") do
    has_crlf? = :binary.match(old_string, "\r\n") != :nomatch
    has_lf? = :binary.match(old_string, "\n") != :nomatch

    if has_lf? and not has_crlf? do
      crlf_old = normalize_newlines(old_string, "\r\n")
      if :binary.match(text, crlf_old) != :nomatch, do: crlf_old, else: nil
    else
      if :binary.match(text, old_string) != :nomatch, do: old_string, else: nil
    end
  end

  defp resolve_search_target(text, old_string, _nl) do
    if :binary.match(text, old_string) != :nomatch, do: old_string, else: nil
  end

  defp scan_matches_bounded(text, matched, replace_all?, delta, max_bytes) do
    text_size = byte_size(text)
    starts_with_lf? = binary_part(matched, 0, 1) == "\n"
    ends_with_cr? = binary_part(matched, byte_size(matched) - 1, 1) == "\r"

    do_scan(
      text,
      matched,
      text_size,
      0,
      starts_with_lf?,
      ends_with_cr?,
      replace_all?,
      delta,
      max_bytes,
      text_size,
      [],
      0
    )
  end

  defp do_scan(
         _text,
         _matched,
         text_size,
         cursor,
         _starts_lf?,
         _ends_cr?,
         _replace_all?,
         _delta,
         _max_bytes,
         _projected,
         acc,
         count
       )
       when cursor >= text_size do
    {:ok, Enum.reverse(acc), count}
  end

  defp do_scan(
         text,
         matched,
         text_size,
         cursor,
         starts_lf?,
         ends_cr?,
         replace_all?,
         delta,
         max_bytes,
         projected,
         acc,
         count
       ) do
    case :binary.match(text, matched, scope: {cursor, text_size - cursor}) do
      :nomatch ->
        {:ok, Enum.reverse(acc), count}

      {pos, len} ->
        splits_crlf? =
          (starts_lf? and pos > 0 and :binary.at(text, pos - 1) == ?\r) or
            (ends_cr? and pos + len < text_size and :binary.at(text, pos + len) == ?\n)

        if splits_crlf? do
          do_scan(
            text,
            matched,
            text_size,
            pos + 1,
            starts_lf?,
            ends_cr?,
            replace_all?,
            delta,
            max_bytes,
            projected,
            acc,
            count
          )
        else
          new_count = count + 1
          new_projected = projected + delta

          cond do
            new_count > 1 and not replace_all? ->
              {:error, :ambiguous_match}

            exceeds_limit?(new_projected, max_bytes) ->
              {:error, :file_too_large}

            new_count > @max_replace_matches ->
              {:error, :too_many_matches}

            true ->
              do_scan(
                text,
                matched,
                text_size,
                pos + len,
                starts_lf?,
                ends_cr?,
                replace_all?,
                delta,
                max_bytes,
                new_projected,
                [{pos, len} | acc],
                new_count
              )
          end
        end
    end
  end

  defp apply_matches(text, matches, replacement) do
    {chunks, last_pos} =
      Enum.reduce(matches, {[], 0}, fn {pos, len}, {acc, cursor} ->
        prefix = binary_part(text, cursor, pos - cursor)
        {[replacement, prefix | acc], pos + len}
      end)

    tail = binary_part(text, last_pos, byte_size(text) - last_pos)
    chunks |> then(&[tail | &1]) |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp exceeds_limit?(_size, :infinity), do: false
  defp exceeds_limit?(size, max_bytes) when is_integer(max_bytes), do: size > max_bytes

  defp format_range_replacement("", _nl, _last_ending, _has_after?), do: ""

  defp format_range_replacement(new_string, nl, last_ending, has_after?) do
    normalized = normalize_newlines(new_string, nl)
    ends_with_nl? = String.ends_with?(normalized, nl)

    cond do
      ends_with_nl? and last_ending == "" and not has_after? ->
        String.replace_suffix(normalized, nl, "")

      not ends_with_nl? and (last_ending != "" or has_after?) ->
        normalized <> if(last_ending != "", do: last_ending, else: nl)

      true ->
        normalized
    end
  end

  defp do_split(text, line_start, pos, size, acc) when pos >= size do
    if line_start < size do
      body = binary_part(text, line_start, size - line_start)
      Enum.reverse([{body, ""} | acc])
    else
      Enum.reverse(acc)
    end
  end

  defp do_split(text, line_start, pos, size, acc) do
    case :binary.at(text, pos) do
      ?\r when pos + 1 < size ->
        if :binary.at(text, pos + 1) == ?\n do
          body = binary_part(text, line_start, pos - line_start)
          do_split(text, pos + 2, pos + 2, size, [{body, "\r\n"} | acc])
        else
          do_split(text, line_start, pos + 1, size, acc)
        end

      ?\n ->
        body = binary_part(text, line_start, pos - line_start)
        do_split(text, pos + 1, pos + 1, size, [{body, "\n"} | acc])

      _byte ->
        do_split(text, line_start, pos + 1, size, acc)
    end
  end
end
