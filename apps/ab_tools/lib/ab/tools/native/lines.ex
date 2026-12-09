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
        if replace_all? do
          {:error, :not_found}
        else
          fuzzy_replace_string(text, old_string, new_string, nl, max_bytes)
        end

      matched ->
        delta = byte_size(normalized_new) - byte_size(matched)

        case scan_matches_bounded(text, matched, replace_all?, delta, max_bytes) do
          {:ok, [], 0} ->
            if replace_all?,
              do: {:error, :not_found},
              else: fuzzy_replace_string(text, old_string, new_string, nl, max_bytes)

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

  # Safe 6-level fallback cascade for single-target edits (#140).
  # Each level requires a unique match; ambiguous matches always error rather
  # than silently corrupting the file.
  @hashline_prefix_re ~r/\A[1-9]\d*:[0-9a-f]{2}\| /

  defp fuzzy_replace_string(text, old_string, new_string, nl, max_bytes) do
    {clean_old, clean_new} = maybe_strip_hashline_prefixes(old_string, new_string)

    if clean_old != old_string and clean_old != "" do
      case exact_replace_once(text, clean_old, clean_new, nl, max_bytes) do
        {:ok, _, _} = ok -> ok
        {:error, :ambiguous_match} = err -> err
        {:error, :file_too_large} = err -> err
        _ -> run_fuzzy_cascade(text, clean_old, clean_new, nl, max_bytes)
      end
    else
      run_fuzzy_cascade(text, old_string, new_string, nl, max_bytes)
    end
  end

  defp maybe_strip_hashline_prefixes(old_string, new_string) do
    old_lines = String.split(String.replace(old_string, "\r\n", "\n"), "\n")

    if old_lines != [] and Enum.all?(old_lines, &Regex.match?(@hashline_prefix_re, &1)) do
      stripped_old = Enum.map_join(old_lines, "\n", &Regex.replace(@hashline_prefix_re, &1, ""))
      new_lines = String.split(String.replace(new_string, "\r\n", "\n"), "\n")

      stripped_new =
        if new_lines != [] and Enum.all?(new_lines, &Regex.match?(@hashline_prefix_re, &1)) do
          Enum.map_join(new_lines, "\n", &Regex.replace(@hashline_prefix_re, &1, ""))
        else
          new_string
        end

      {stripped_old, stripped_new}
    else
      {old_string, new_string}
    end
  end

  defp exact_replace_once(text, old_string, new_string, nl, max_bytes) do
    normalized_new = normalize_newlines(new_string, nl)

    case resolve_search_target(text, old_string, nl) do
      nil ->
        {:error, :not_found}

      matched ->
        delta = byte_size(normalized_new) - byte_size(matched)

        case scan_matches_bounded(text, matched, false, delta, max_bytes) do
          {:ok, [], 0} -> {:error, :not_found}
          {:ok, matches, count} -> {:ok, apply_matches(text, matches, normalized_new), count}
          {:error, _} = err -> err
        end
    end
  end

  defp run_fuzzy_cascade(text, old_string, new_string, nl, max_bytes) do
    file_lines = split_lines(text)
    file_bodies = Enum.map(file_lines, &elem(&1, 0))
    old_lines = split_raw_lines(old_string)

    strategies = [
      fn -> match_indent_flexible(text, file_bodies, old_lines, new_string, max_bytes) end,
      fn -> match_line_trimmed(text, file_bodies, old_lines, new_string, max_bytes) end,
      fn -> match_trimmed_boundary(text, file_bodies, old_string, new_string, nl, max_bytes) end,
      fn ->
        match_escape_and_unicode(text, file_bodies, old_string, new_string, nl, max_bytes)
      end,
      fn -> match_safe_block_anchor(text, file_bodies, old_lines, new_string, max_bytes) end
    ]

    Enum.reduce_while(strategies, {:error, :not_found}, fn strategy, _acc ->
      case strategy.() do
        {:ok, _, _} = ok -> {:halt, ok}
        {:error, :ambiguous_match} = err -> {:halt, err}
        {:error, :file_too_large} = err -> {:halt, err}
        {:error, :not_found} -> {:cont, {:error, :not_found}}
      end
    end)
  end

  defp split_raw_lines(str) do
    normalized = String.replace(str, "\r\n", "\n")

    normalized
    |> String.replace_suffix("\n", "")
    |> String.split("\n")
  end

  # Level 2: LineTrimmed
  defp match_line_trimmed(text, file_bodies, old_lines, new_string, max_bytes) do
    target = Enum.map(old_lines, &String.trim/1)
    len = length(target)

    if len == 0 or Enum.all?(target, &(&1 == "")) do
      {:error, :not_found}
    else
      trimmed_file = Enum.map(file_bodies, &String.trim/1)
      matches = find_window_indices(trimmed_file, target, len)

      case matches do
        [] -> {:error, :not_found}
        [idx] -> replace_line_range(text, idx + 1, idx + len, new_string, max_bytes)
        _many -> {:error, :ambiguous_match}
      end
    end
  end

  # Level 3: IndentationFlexible (dedent + re-indent new_string by matched indent delta)
  defp match_indent_flexible(text, file_bodies, old_lines, new_string, max_bytes) do
    len = length(old_lines)
    old_indent = common_indent(old_lines)
    dedented_old = Enum.map(old_lines, &strip_prefix_indent(&1, old_indent))

    if len == 0 or Enum.all?(dedented_old, &(String.trim(&1) == "")) do
      {:error, :not_found}
    else
      total = length(file_bodies)

      matches =
        if total < len do
          []
        else
          for idx <- 0..(total - len),
              window = Enum.slice(file_bodies, idx, len),
              win_indent = common_indent(window),
              Enum.map(window, &strip_prefix_indent(&1, win_indent)) == dedented_old do
            {idx, win_indent}
          end
        end

      case matches do
        [] ->
          {:error, :not_found}

        [{idx, win_indent}] ->
          adjusted_new = reindent_block(new_string, old_indent, win_indent)
          replace_line_range(text, idx + 1, idx + len, adjusted_new, max_bytes)

        _many ->
          {:error, :ambiguous_match}
      end
    end
  end

  # Level 4: TrimmedBoundary (strip accidental leading/trailing blank lines)
  defp match_trimmed_boundary(text, file_bodies, old_string, new_string, nl, max_bytes) do
    trimmed_old = String.trim(old_string, "\n") |> String.trim("\r")

    if trimmed_old == "" or trimmed_old == old_string do
      {:error, :not_found}
    else
      trimmed_new = String.trim(new_string, "\n") |> String.trim("\r")

      case exact_replace_once(text, trimmed_old, trimmed_new, nl, max_bytes) do
        {:ok, _, _} = ok ->
          ok

        {:error, :not_found} ->
          match_line_trimmed(
            text,
            file_bodies,
            split_raw_lines(trimmed_old),
            trimmed_new,
            max_bytes
          )

        err ->
          err
      end
    end
  end

  # Level 5: EscapeNormalized + Unicode smart-quote/dash normalization
  defp match_escape_and_unicode(text, file_bodies, old_string, new_string, _nl, max_bytes) do
    norm_old = old_string |> unescape_literals() |> normalize_unicode_punct()
    norm_old_lines = split_raw_lines(norm_old) |> Enum.map(&String.trim/1)
    len = length(norm_old_lines)

    if len == 0 or Enum.all?(norm_old_lines, &(&1 == "")) do
      {:error, :not_found}
    else
      norm_file =
        Enum.map(file_bodies, fn l -> l |> normalize_unicode_punct() |> String.trim() end)

      case find_window_indices(norm_file, norm_old_lines, len) do
        [] -> {:error, :not_found}
        [idx] -> replace_line_range(text, idx + 1, idx + len, new_string, max_bytes)
        _many -> {:error, :ambiguous_match}
      end
    end
  end

  # Level 6: SafeBlockAnchor (>= 3 lines, exact trimmed first+last line, middle similarity >= 0.85)
  defp match_safe_block_anchor(text, file_bodies, old_lines, new_string, max_bytes) do
    len = length(old_lines)

    if len < 3 or length(file_bodies) < len do
      {:error, :not_found}
    else
      first_t = String.trim(hd(old_lines))
      last_t = String.trim(List.last(old_lines))
      mid_old = old_lines |> Enum.slice(1..(len - 2)) |> Enum.map_join("\n", &String.trim/1)

      if first_t == "" or last_t == "" do
        {:error, :not_found}
      else
        total = length(file_bodies)

        scored =
          for idx <- 0..(total - len),
              String.trim(Enum.at(file_bodies, idx)) == first_t,
              String.trim(Enum.at(file_bodies, idx + len - 1)) == last_t do
            mid_win =
              file_bodies
              |> Enum.slice((idx + 1)..(idx + len - 2))
              |> Enum.map_join("\n", &String.trim/1)

            {idx, String.jaro_distance(mid_old, mid_win)}
          end

        high = Enum.filter(scored, fn {_idx, score} -> score >= 0.85 end)

        case high do
          [{idx, _score}] ->
            # Ensure no second close competitor exists
            others = Enum.count(scored, fn {i, score} -> i != idx and score >= 0.75 end)

            if others == 0 do
              replace_line_range(text, idx + 1, idx + len, new_string, max_bytes)
            else
              {:error, :ambiguous_match}
            end

          [] ->
            {:error, :not_found}

          _many ->
            {:error, :ambiguous_match}
        end
      end
    end
  end

  defp find_window_indices(list, target, len) do
    total = length(list)

    if total < len do
      []
    else
      Enum.reduce(0..(total - len), [], fn idx, acc ->
        if Enum.slice(list, idx, len) == target, do: [idx | acc], else: acc
      end)
      |> Enum.reverse()
    end
  end

  defp common_indent(lines) do
    lines
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.map(&leading_ws/1)
    |> case do
      [] -> ""
      indents -> Enum.min_by(indents, &byte_size/1)
    end
  end

  defp leading_ws(line) do
    case Regex.run(~r/\A[ \t]*/, line) do
      [ws] -> ws
      _ -> ""
    end
  end

  defp strip_prefix_indent(line, ""), do: line

  defp strip_prefix_indent(line, indent) do
    if String.starts_with?(line, indent) do
      String.replace_prefix(line, indent, "")
    else
      String.trim_leading(line)
    end
  end

  defp reindent_block(new_string, old_indent, win_indent) when old_indent == win_indent,
    do: new_string

  defp reindent_block(new_string, old_indent, win_indent) do
    new_string
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      if String.trim(line) == "" do
        ""
      else
        win_indent <> strip_prefix_indent(line, old_indent)
      end
    end)
  end

  defp unescape_literals(str) do
    str
    |> String.replace("\\n", "\n")
    |> String.replace("\\t", "\t")
    |> String.replace("\\\"", "\"")
  end

  defp normalize_unicode_punct(str) do
    str
    |> String.replace(["\u2018", "\u2019", "\u201A", "\u201B"], "'")
    |> String.replace(["\u201C", "\u201D", "\u201E", "\u201F"], "\"")
    |> String.replace(["\u2013", "\u2014", "\u2212"], "-")
    |> String.replace("\u00A0", " ")
  end

  @doc """
  Finds the closest matching 7-line region in `text` for `query` and formats it
  with `Hashline` anchors (`line:hh| content`) so edit misses self-heal in 1 turn.
  """
  @spec nearest_region(String.t(), String.t()) :: String.t() | nil
  def nearest_region(text, query) when is_binary(text) and is_binary(query) do
    file_bodies = text |> split_lines() |> Enum.map(&elem(&1, 0))
    total = length(file_bodies)

    needle =
      query
      |> String.replace("\r\n", "\n")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.find("", &(&1 != ""))

    if total == 0 or needle == "" do
      nil
    else
      {best_idx, best_score} =
        file_bodies
        |> Enum.with_index()
        |> Enum.reduce({0, 0.0}, fn {line, idx}, {b_idx, b_score} ->
          trimmed = String.trim(line)

          score =
            cond do
              trimmed == "" -> 0.0
              String.contains?(trimmed, needle) or String.contains?(needle, trimmed) -> 0.95
              true -> String.jaro_distance(trimmed, needle)
            end

          if score > b_score, do: {idx, score}, else: {b_idx, b_score}
        end)

      if best_score >= 0.55 do
        s_idx = max(0, best_idx - 2)
        e_idx = min(total - 1, best_idx + 4)
        window = Enum.slice(file_bodies, s_idx..e_idx)
        AB.Tools.Native.Hashline.format_lines(window, s_idx + 1)
      else
        nil
      end
    end
  end

  def nearest_region(_, _), do: nil
end
