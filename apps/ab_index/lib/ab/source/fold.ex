defmodule AB.Source.Fold do
  @moduledoc """
  Computes deterministic folding ranges for source documents (Elixir `do`/`end`,
  brace-delimited blocks, and consecutive comment blocks).
  """

  @type range :: %{
          start_line: pos_integer(),
          end_line: pos_integer(),
          kind: :block | :comment
        }

  @doc "Computes folding ranges from a list of line strings and a detected language."
  @spec compute([String.t()], AB.Source.Lexer.language()) :: [range()]
  def compute(lines, language) when is_list(lines) do
    block_ranges =
      case language do
        :elixir -> elixir_do_end_folds(lines)
        lang when lang in [:c, :javascript, :json] -> brace_folds(lines)
        _ -> indent_folds(lines)
      end

    (block_ranges ++ comment_folds(lines, language))
    |> Enum.filter(&(&1.end_line > &1.start_line))
    |> Enum.uniq()
    |> Enum.sort_by(&{&1.start_line, -&1.end_line})
  end

  defp elixir_do_end_folds(lines) do
    {_stack, ranges} =
      lines
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {line, num}, {stack, acc} ->
        trimmed = String.trim(line)

        cond do
          String.starts_with?(trimmed, "#") ->
            {stack, acc}

          opens_elixir_block?(trimmed) ->
            {[num | stack], acc}

          closes_elixir_block?(trimmed) ->
            case stack do
              [start_line | rest] ->
                {rest, [%{start_line: start_line, end_line: num, kind: :block} | acc]}

              [] ->
                {[], acc}
            end

          true ->
            {stack, acc}
        end
      end)

    ranges
  end

  defp opens_elixir_block?(trimmed) do
    (Regex.match?(~r/\bdo\s*$/, trimmed) or Regex.match?(~r/\bfn\b.*->\s*$/, trimmed)) and
      not Regex.match?(~r/\bend\s*$/, trimmed)
  end

  defp closes_elixir_block?(trimmed) do
    Regex.match?(~r/^end(\b|\)|\]|\}|,)/, trimmed)
  end

  defp brace_folds(lines) do
    {_stack, ranges} =
      lines
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {line, num}, {stack, acc} ->
        opens = count_char(line, "{") + count_char(line, "[")
        closes = count_char(line, "}") + count_char(line, "]")

        cond do
          opens > closes ->
            {List.duplicate(num, opens - closes) ++ stack, acc}

          closes > opens ->
            pop_braces(stack, closes - opens, num, acc)

          true ->
            {stack, acc}
        end
      end)

    ranges
  end

  defp pop_braces(stack, 0, _line, acc), do: {stack, acc}
  defp pop_braces([], _n, _line, acc), do: {[], acc}

  defp pop_braces([start | rest], n, line, acc) do
    pop_braces(rest, n - 1, line, [%{start_line: start, end_line: line, kind: :block} | acc])
  end

  defp indent_folds(lines) do
    indexed =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, num} -> {num, String.trim(line), leading_spaces(line)} end)

    {ranges, _} =
      Enum.reduce(indexed, {[], []}, fn
        {_num, "", _indent}, state ->
          state

        {num, _trimmed, indent}, {acc, stack} ->
          {closed, remaining} =
            Enum.split_while(stack, fn {_start, start_indent} -> indent <= start_indent end)

          new_ranges =
            for {start, _} <- closed, num - 1 > start do
              %{start_line: start, end_line: num - 1, kind: :block}
            end

          {new_ranges ++ acc, [{num, indent} | remaining]}
      end)

    ranges
  end

  defp comment_folds(lines, language) do
    prefix =
      case language do
        :elixir -> "#"
        :erlang -> "%"
        :sql -> "--"
        lang when lang in [:c, :javascript] -> "//"
        _ -> nil
      end

    if prefix do
      {ranges, current} =
        lines
        |> Enum.with_index(1)
        |> Enum.reduce({[], nil}, fn {line, num}, {acc, span} ->
          if String.starts_with?(String.trim_leading(line), prefix) do
            case span do
              nil -> {acc, {num, num}}
              {s, _e} -> {acc, {s, num}}
            end
          else
            case span do
              {s, e} when e > s -> {[%{start_line: s, end_line: e, kind: :comment} | acc], nil}
              _ -> {acc, nil}
            end
          end
        end)

      case current do
        {s, e} when e > s -> [%{start_line: s, end_line: e, kind: :comment} | ranges]
        _ -> ranges
      end
    else
      []
    end
  end

  defp count_char(line, char) do
    byte_size(line) - byte_size(String.replace(line, char, ""))
  end

  defp leading_spaces(line) do
    byte_size(line) - byte_size(String.trim_leading(line))
  end
end
