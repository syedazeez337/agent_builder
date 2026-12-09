defmodule AB.Tools.ShellAST do
  @moduledoc """
  Pure-Elixir LL(1) POSIX-subset command parser and in-BEAM pipeline filter
  interpreter (#146).

  Allows `AB.Tools.Native.Shell` to execute safe POSIX command idioms
  (`VAR=val cmd`, `cd dir && cmd`, `cmd1 || cmd2`, `cmd1 ; cmd2`, `2>&1`, and
  `| head`/`tail`/`grep`/`wc`/`sort`/`uniq`/`cat`) identically across native
  Windows, macOS, and Linux without ever invoking `/bin/sh -c` or `cmd /c`.

  Unsafe shell constructs (`$(...)`, backticks, background `&`, arbitrary
  file redirections `>`/`<`, subshells `(...)`) are rejected fail-closed at
  parse time.
  """

  @env_assign_re ~r/\A([A-Za-z_][A-Za-z0-9_]*)=(.*)\z/s
  @beam_filters MapSet.new(["head", "tail", "grep", "wc", "sort", "uniq", "cat"])

  @type combinator :: :always | :on_success | :on_failure
  @type simple_cmd :: %{
          env: [{String.t(), String.t()}],
          program: String.t(),
          args: [String.t()]
        }
  @type step :: %{on: combinator(), pipeline: [simple_cmd()]}

  @doc "Returns `true` if `command` uses compound POSIX-subset syntax."
  @spec compound?(String.t()) :: boolean()
  def compound?(command) when is_binary(command) do
    trimmed = String.trim(command)

    String.contains?(trimmed, ["&&", "||", "|", ";", "2>&1"]) or
      String.starts_with?(trimmed, "cd ") or
      Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=\S*\s+/, trimmed)
  end

  def compound?(_), do: false

  @doc "Returns `true` if `program` is handled as an in-BEAM pure-Elixir pipeline filter."
  @spec beam_filter?(String.t()) :: boolean()
  def beam_filter?(program) when is_binary(program), do: MapSet.member?(@beam_filters, program)
  def beam_filter?(_), do: false

  @doc """
  Parses a safe POSIX-subset command string into an ordered list of pipeline steps.

  Returns `{:ok, [step()]}` or `{:error, {:unsupported_shell_syntax, atom()}}`.
  """
  @spec parse(String.t()) :: {:ok, [step()]} | {:error, {:unsupported_shell_syntax, atom()}}
  def parse(command) when is_binary(command) do
    with {:ok, tokens} <- tokenize(String.trim(command)),
         true <- tokens != [] do
      parse_steps(tokens, :always, [])
    else
      false -> {:error, {:unsupported_shell_syntax, :empty_command}}
      error -> error
    end
  end

  @doc """
  Applies an in-BEAM pure-Elixir filter (`head`, `tail`, `grep`, `wc`, `sort`,
  `uniq`, `cat`) to `input` text, returning `{exit_code, output}`.
  """
  @spec apply_beam_filter(String.t(), [String.t()], String.t()) :: {non_neg_integer(), String.t()}
  def apply_beam_filter("cat", _args, input), do: {0, input}

  def apply_beam_filter("head", args, input) do
    n = parse_count_arg(args, 10)
    lines = split_lines_keep_empty(input)
    out = lines |> Enum.take(n) |> join_lines(input)
    {0, out}
  end

  def apply_beam_filter("tail", args, input) do
    n = parse_count_arg(args, 10)
    lines = split_lines_keep_empty(input)
    out = lines |> Enum.take(-n) |> join_lines(input)
    {0, out}
  end

  def apply_beam_filter("wc", args, input) do
    lines = if input == "", do: 0, else: length(split_lines_keep_empty(input))
    words = input |> String.split(~r/\s+/, trim: true) |> length()
    bytes = byte_size(input)

    cond do
      "-l" in args -> {0, "#{lines}\n"}
      "-w" in args -> {0, "#{words}\n"}
      "-c" in args -> {0, "#{bytes}\n"}
      true -> {0, "#{lines} #{words} #{bytes}\n"}
    end
  end

  def apply_beam_filter("sort", args, input) do
    lines = split_lines_keep_empty(input)
    unique? = "-u" in args
    reverse? = "-r" in args
    numeric? = "-n" in args

    sorted =
      if numeric? do
        Enum.sort_by(lines, fn l ->
          case Float.parse(String.trim(l)) do
            {num, _} -> num
            :error -> 0.0
          end
        end)
      else
        Enum.sort(lines)
      end

    sorted = if reverse?, do: Enum.reverse(sorted), else: sorted
    sorted = if unique?, do: Enum.uniq(sorted), else: sorted
    {0, join_lines(sorted, input)}
  end

  def apply_beam_filter("uniq", args, input) do
    lines = split_lines_keep_empty(input)
    count? = "-c" in args
    ignore_case? = "-i" in args

    grouped =
      Enum.chunk_by(lines, fn l ->
        if ignore_case?, do: String.downcase(l), else: l
      end)

    out_lines =
      Enum.map(grouped, fn grp ->
        if count?, do: "#{length(grp)} #{hd(grp)}", else: hd(grp)
      end)

    {0, join_lines(out_lines, input)}
  end

  def apply_beam_filter("grep", args, input) do
    {flags, rest} = Enum.split_with(args, &String.starts_with?(&1, "-"))
    flag_chars = flags |> Enum.map_join(&String.trim_leading(&1, "-"))
    ignore_case? = String.contains?(flag_chars, "i")
    invert? = String.contains?(flag_chars, "v")
    line_num? = String.contains?(flag_chars, "n")
    count_only? = String.contains?(flag_chars, "c")
    fixed? = String.contains?(flag_chars, "F")

    case rest do
      [pattern | _] ->
        lines = split_lines_keep_empty(input)
        matcher = build_grep_matcher(pattern, ignore_case?, fixed?)

        matched =
          lines
          |> Enum.with_index(1)
          |> Enum.filter(fn {line, _idx} ->
            hit = matcher.(line)
            if invert?, do: not hit, else: hit
          end)

        cond do
          count_only? ->
            {if(matched == [], do: 1, else: 0), "#{length(matched)}\n"}

          matched == [] ->
            {1, ""}

          true ->
            formatted =
              Enum.map(matched, fn {line, idx} ->
                if line_num?, do: "#{idx}:#{line}", else: line
              end)

            {0, Enum.join(formatted, "\n") <> "\n"}
        end

      [] ->
        {2, "grep: missing pattern\n"}
    end
  end

  defp build_grep_matcher(pattern, ignore_case?, true) do
    needle = if ignore_case?, do: String.downcase(pattern), else: pattern

    fn line ->
      hay = if ignore_case?, do: String.downcase(line), else: line
      String.contains?(hay, needle)
    end
  end

  defp build_grep_matcher(pattern, ignore_case?, false) do
    opts = if ignore_case?, do: "i", else: ""

    case Regex.compile(pattern, opts) do
      {:ok, re} -> fn line -> Regex.match?(re, line) end
      {:error, _} -> build_grep_matcher(pattern, ignore_case?, true)
    end
  end

  defp parse_count_arg(args, default) do
    case args do
      ["-n", num | _] -> parse_pos_int(num, default)
      ["-n" <> num | _] when num != "" -> parse_pos_int(num, default)
      ["-" <> num | _] -> parse_pos_int(num, default)
      _ -> default
    end
  end

  defp parse_pos_int(str, default) do
    case Integer.parse(String.trim(str)) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp split_lines_keep_empty(""), do: []

  defp split_lines_keep_empty(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.replace_suffix("\n", "")
    |> String.split("\n")
  end

  defp join_lines([], _orig), do: ""

  defp join_lines(lines, orig) do
    joined = Enum.join(lines, "\n")
    if String.ends_with?(orig, "\n"), do: joined <> "\n", else: joined
  end

  # --- LL(1) Tokenizer ---

  defp tokenize(bin), do: do_tok(bin, :normal, [], [], false)

  defp do_tok("", :normal, [], acc, false), do: {:ok, Enum.reverse(acc)}

  defp do_tok("", :normal, cur, acc, true) do
    tok = cur |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, Enum.reverse([{:word, tok} | acc])}
  end

  defp do_tok("", _quote, _cur, _acc, _in_tok),
    do: {:error, {:unsupported_shell_syntax, :unclosed_quote}}

  defp do_tok(<<?\n, _::binary>>, :normal, _cur, _acc, _in_tok),
    do: {:error, {:unsupported_shell_syntax, :newline}}

  defp do_tok(<<?\r, _::binary>>, :normal, _cur, _acc, _in_tok),
    do: {:error, {:unsupported_shell_syntax, :newline}}

  defp do_tok("2>&1" <> rest, :normal, [], acc, false) do
    do_tok(rest, :normal, [], acc, false)
  end

  defp do_tok("&&" <> rest, :normal, cur, acc, in_tok) do
    acc = flush_word(cur, acc, in_tok)
    do_tok(rest, :normal, [], [{:op, :and} | acc], false)
  end

  defp do_tok("||" <> rest, :normal, cur, acc, in_tok) do
    acc = flush_word(cur, acc, in_tok)
    do_tok(rest, :normal, [], [{:op, :or} | acc], false)
  end

  defp do_tok("|" <> rest, :normal, cur, acc, in_tok) do
    acc = flush_word(cur, acc, in_tok)
    do_tok(rest, :normal, [], [{:op, :pipe} | acc], false)
  end

  defp do_tok(";" <> rest, :normal, cur, acc, in_tok) do
    acc = flush_word(cur, acc, in_tok)
    do_tok(rest, :normal, [], [{:op, :semi} | acc], false)
  end

  defp do_tok("$(" <> _rest, mode, _cur, _acc, _in_tok) when mode in [:normal, :double],
    do: {:error, {:unsupported_shell_syntax, :command_substitution}}

  defp do_tok("`" <> _rest, mode, _cur, _acc, _in_tok) when mode in [:normal, :double],
    do: {:error, {:unsupported_shell_syntax, :command_substitution}}

  defp do_tok("&" <> _rest, :normal, _cur, _acc, _in_tok),
    do: {:error, {:unsupported_shell_syntax, :background_operator}}

  defp do_tok(<<ch, _::binary>>, :normal, _cur, _acc, _in_tok) when ch in [?>, ?<],
    do: {:error, {:unsupported_shell_syntax, :redirection}}

  defp do_tok(<<ch, _::binary>>, :normal, _cur, _acc, _in_tok) when ch in [?(, ?)],
    do: {:error, {:unsupported_shell_syntax, :subshell}}

  defp do_tok(<<ch, rest::binary>>, :normal, cur, acc, in_tok) when ch in [?\s, ?\t] do
    do_tok(rest, :normal, [], flush_word(cur, acc, in_tok), false)
  end

  defp do_tok(<<?', rest::binary>>, :normal, cur, acc, _in_tok),
    do: do_tok(rest, :single, cur, acc, true)

  defp do_tok(<<?', rest::binary>>, :single, cur, acc, _in_tok),
    do: do_tok(rest, :normal, cur, acc, true)

  defp do_tok(<<?", rest::binary>>, :normal, cur, acc, _in_tok),
    do: do_tok(rest, :double, cur, acc, true)

  defp do_tok(<<?", rest::binary>>, :double, cur, acc, _in_tok),
    do: do_tok(rest, :normal, cur, acc, true)

  defp do_tok(<<?\\, escaped, rest::binary>>, :double, cur, acc, _in_tok),
    do: do_tok(rest, :double, [<<escaped>> | cur], acc, true)

  defp do_tok(<<ch, rest::binary>>, mode, cur, acc, _in_tok),
    do: do_tok(rest, mode, [<<ch>> | cur], acc, true)

  defp flush_word(_cur, acc, false), do: acc

  defp flush_word(cur, acc, true) do
    tok = cur |> Enum.reverse() |> IO.iodata_to_binary()
    [{:word, tok} | acc]
  end

  # --- LL(1) Parser ---

  defp parse_steps([], _on, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_steps(tokens, on, acc) do
    {seg, rest} = split_until_list_op(tokens, [])

    case parse_pipeline(seg) do
      {:ok, pipeline} ->
        step = %{on: on, pipeline: pipeline}

        case rest do
          [] -> {:ok, Enum.reverse([step | acc])}
          [{:op, :and} | tail] when tail != [] -> parse_steps(tail, :on_success, [step | acc])
          [{:op, :or} | tail] when tail != [] -> parse_steps(tail, :on_failure, [step | acc])
          [{:op, :semi} | tail] -> parse_steps(tail, :always, [step | acc])
          _ -> {:error, {:unsupported_shell_syntax, :dangling_operator}}
        end

      error ->
        error
    end
  end

  defp split_until_list_op([], acc), do: {Enum.reverse(acc), []}

  defp split_until_list_op([{:op, op} | _] = rest, acc) when op in [:and, :or, :semi],
    do: {Enum.reverse(acc), rest}

  defp split_until_list_op([head | tail], acc),
    do: split_until_list_op(tail, [head | acc])

  defp parse_pipeline([]), do: {:error, {:unsupported_shell_syntax, :empty_command}}

  defp parse_pipeline(tokens) do
    tokens
    |> split_by_pipe([], [])
    |> Enum.reduce_while({:ok, []}, fn words, {:ok, acc} ->
      case parse_simple_cmd(words) do
        {:ok, cmd} -> {:cont, {:ok, [cmd | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, cmds} -> {:ok, Enum.reverse(cmds)}
      error -> error
    end
  end

  defp split_by_pipe([], cur, acc), do: Enum.reverse([Enum.reverse(cur) | acc])

  defp split_by_pipe([{:op, :pipe} | rest], cur, acc),
    do: split_by_pipe(rest, [], [Enum.reverse(cur) | acc])

  defp split_by_pipe([{:word, w} | rest], cur, acc),
    do: split_by_pipe(rest, [w | cur], acc)

  defp parse_simple_cmd([]), do: {:error, {:unsupported_shell_syntax, :empty_command}}

  defp parse_simple_cmd(words) do
    {env, rest} = extract_leading_env(words, [])

    case rest do
      [program | args] when program != "" ->
        {:ok, %{env: env, program: program, args: args}}

      _ ->
        {:error, {:unsupported_shell_syntax, :missing_command}}
    end
  end

  defp extract_leading_env([word | rest] = all, acc) do
    case Regex.run(@env_assign_re, word) do
      [_, key, val] when rest != [] ->
        extract_leading_env(rest, [{key, val} | acc])

      _ ->
        {Enum.reverse(acc), all}
    end
  end

  defp extract_leading_env([], acc), do: {Enum.reverse(acc), []}
end
