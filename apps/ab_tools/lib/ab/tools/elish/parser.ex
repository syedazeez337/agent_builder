defmodule AB.Tools.Elish.Parser do
  @moduledoc """
  Pure-Elixir POSIX-subset command parser for `AB.Tools.Elish`.

  Parses simple commands, pipes (`|`), boolean/sequential chains (`&&`, `||`, `;`),
  and basic output redirections (`>`, `>>`, `2>&1`, `2>/dev/null`).

  Returns `:fallback` for shell constructs that require a full shell interpreter
  (control-flow keywords, subshells, command substitution, variable expansion,
  heredocs, or background `&`), so callers cleanly delegate those to the
  persistent shell session.
  """

  @type redirect ::
          {:stdout_write, String.t()}
          | {:stdout_append, String.t()}
          | :stderr_to_stdout
          | :stderr_null

  @type command :: %{
          argv: [String.t()],
          redirects: [redirect()]
        }

  @type pipeline :: [command()]
  @type chain_op :: :start | :and | :or | :seq
  @type parsed :: {:chain, [{chain_op(), pipeline()}]}

  @reserved_keywords MapSet.new([
                       "if",
                       "then",
                       "else",
                       "elif",
                       "fi",
                       "for",
                       "while",
                       "until",
                       "do",
                       "done",
                       "case",
                       "esac",
                       "function",
                       "in"
                     ])

  @doc """
  Parses `input` into a structured chain of pipelines, or returns `:fallback`
  if the command uses shell features outside the pure-Elixir subset.
  """
  @spec parse(String.t()) :: {:ok, parsed()} | :fallback
  def parse(input) when is_binary(input) do
    trimmed = String.trim(input)

    if trimmed == "" or String.contains?(trimmed, ["\r", "\n", <<0>>]) do
      :fallback
    else
      with {:ok, tokens} <- tokenize(trimmed, []),
           {:ok, chain} <- build_chain(tokens) do
        {:ok, {:chain, chain}}
      end
    end
  end

  @doc """
  Normalizes MSYS/Git-Bash drive paths like `/c/Users/foo` to `C:/Users/foo`
  on Windows; returns `path` unchanged on Unix or when already native.
  """
  @spec normalize_path(String.t()) :: String.t()
  def normalize_path(path) when is_binary(path) do
    if match?({:win32, _}, :os.type()) do
      case path do
        <<"/", drive, "/", rest::binary>>
        when (drive >= ?a and drive <= ?z) or (drive >= ?A and drive <= ?Z) ->
          String.upcase(<<drive>>) <> ":/" <> rest

        <<"/", drive>>
        when (drive >= ?a and drive <= ?z) or (drive >= ?A and drive <= ?Z) ->
          String.upcase(<<drive>>) <> ":/"

        other ->
          other
      end
    else
      path
    end
  end

  # --- Tokenizer ---

  defp tokenize(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp tokenize(<<c, rest::binary>>, acc) when c in [?\s, ?\t] do
    tokenize(rest, acc)
  end

  # Unsupported shell constructs -> immediate fallback
  defp tokenize(<<c, _rest::binary>>, _acc) when c in [?$, ?`, ?(, ?), ?{, ?}, ?<] do
    :fallback
  end

  defp tokenize(<<"&&", rest::binary>>, acc), do: tokenize(rest, [{:op, :and} | acc])
  defp tokenize(<<"||", rest::binary>>, acc), do: tokenize(rest, [{:op, :or} | acc])
  defp tokenize(<<"|", rest::binary>>, acc), do: tokenize(rest, [{:op, :pipe} | acc])
  defp tokenize(<<";", rest::binary>>, acc), do: tokenize(rest, [{:op, :seq} | acc])
  defp tokenize(<<"&", _rest::binary>>, _acc), do: :fallback

  defp tokenize(<<"2>&1", rest::binary>>, acc),
    do: tokenize(rest, [{:redir, :stderr_to_stdout} | acc])

  defp tokenize(<<"2>/dev/null", rest::binary>>, acc),
    do: tokenize(rest, [{:redir, :stderr_null} | acc])

  defp tokenize(<<">>", rest::binary>>, acc), do: tokenize(rest, [{:redir_op, :append} | acc])
  defp tokenize(<<">", rest::binary>>, acc), do: tokenize(rest, [{:redir_op, :write} | acc])

  defp tokenize(bin, acc) do
    case read_word(bin, []) do
      {:ok, word, rest} -> tokenize(rest, [{:word, word} | acc])
      :fallback -> :fallback
    end
  end

  defp read_word(<<>>, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc)), <<>>}

  defp read_word(<<c, _::binary>> = rest, acc) when c in [?\s, ?\t, ?|, ?&, ?;, ?>, ?<] do
    {:ok, IO.iodata_to_binary(Enum.reverse(acc)), rest}
  end

  defp read_word(<<c, _::binary>>, _acc) when c in [?$, ?`, ?(, ?), ?{, ?}] do
    :fallback
  end

  defp read_word(<<"'", rest::binary>>, acc) do
    case read_single_quoted(rest, acc) do
      {:ok, acc2, rest2} -> read_word(rest2, acc2)
      :fallback -> :fallback
    end
  end

  defp read_word(<<"\"", rest::binary>>, acc) do
    case read_double_quoted(rest, acc) do
      {:ok, acc2, rest2} -> read_word(rest2, acc2)
      :fallback -> :fallback
    end
  end

  defp read_word(<<"\\", c, rest::binary>>, acc) do
    read_word(rest, [<<c>> | acc])
  end

  defp read_word(<<"\\">>, _acc), do: :fallback

  defp read_word(<<c, rest::binary>>, acc) do
    read_word(rest, [<<c>> | acc])
  end

  defp read_single_quoted(<<>>, _acc), do: :fallback
  defp read_single_quoted(<<"'", rest::binary>>, acc), do: {:ok, acc, rest}

  defp read_single_quoted(<<c, rest::binary>>, acc) do
    read_single_quoted(rest, [<<c>> | acc])
  end

  defp read_double_quoted(<<>>, _acc), do: :fallback
  defp read_double_quoted(<<"\"", rest::binary>>, acc), do: {:ok, acc, rest}

  defp read_double_quoted(<<c, _::binary>>, _acc) when c in [?$, ?`] do
    :fallback
  end

  defp read_double_quoted(<<"\\\"", rest::binary>>, acc),
    do: read_double_quoted(rest, ["\"" | acc])

  defp read_double_quoted(<<"\\\\", rest::binary>>, acc),
    do: read_double_quoted(rest, ["\\" | acc])

  defp read_double_quoted(<<"\\n", rest::binary>>, acc),
    do: read_double_quoted(rest, ["\n" | acc])

  defp read_double_quoted(<<"\\t", rest::binary>>, acc),
    do: read_double_quoted(rest, ["\t" | acc])

  defp read_double_quoted(<<c, rest::binary>>, acc) do
    read_double_quoted(rest, [<<c>> | acc])
  end

  # --- AST Builder ---

  defp build_chain([]), do: :fallback

  defp build_chain(tokens) do
    split_chain(tokens, :start, [], [])
  end

  defp split_chain([], op, cur_tokens, acc) do
    with {:ok, pipeline} <- build_pipeline(Enum.reverse(cur_tokens)) do
      {:ok, Enum.reverse([{op, pipeline} | acc])}
    end
  end

  defp split_chain([{:op, next_op} | rest], op, cur_tokens, acc)
       when next_op in [:and, :or, :seq] do
    if cur_tokens == [] do
      :fallback
    else
      with {:ok, pipeline} <- build_pipeline(Enum.reverse(cur_tokens)) do
        if rest == [] and next_op == :seq do
          {:ok, Enum.reverse([{op, pipeline} | acc])}
        else
          split_chain(rest, next_op, [], [{op, pipeline} | acc])
        end
      end
    end
  end

  defp split_chain([tok | rest], op, cur_tokens, acc) do
    split_chain(rest, op, [tok | cur_tokens], acc)
  end

  defp build_pipeline([]), do: :fallback

  defp build_pipeline(tokens) do
    split_pipes(tokens, [], [])
  end

  defp split_pipes([], cur, acc) do
    with {:ok, cmd} <- build_command(Enum.reverse(cur)) do
      {:ok, Enum.reverse([cmd | acc])}
    end
  end

  defp split_pipes([{:op, :pipe} | rest], cur, acc) do
    if cur == [] or rest == [] do
      :fallback
    else
      with {:ok, cmd} <- build_command(Enum.reverse(cur)) do
        split_pipes(rest, [], [cmd | acc])
      end
    end
  end

  defp split_pipes([tok | rest], cur, acc) do
    split_pipes(rest, [tok | cur], acc)
  end

  defp build_command(tokens) do
    parse_cmd_tokens(tokens, [], [])
  end

  defp parse_cmd_tokens([], [], _redirs), do: :fallback

  defp parse_cmd_tokens([], argv_rev, redirs_rev) do
    argv = Enum.reverse(argv_rev)
    [head | _] = argv

    if MapSet.member?(@reserved_keywords, head) or String.contains?(head, "=") do
      :fallback
    else
      {:ok, %{argv: argv, redirects: Enum.reverse(redirs_rev)}}
    end
  end

  defp parse_cmd_tokens([{:word, w} | rest], argv, redirs) do
    parse_cmd_tokens(rest, [w | argv], redirs)
  end

  defp parse_cmd_tokens([{:redir, r} | rest], argv, redirs) do
    parse_cmd_tokens(rest, argv, [r | redirs])
  end

  defp parse_cmd_tokens([{:redir_op, :write}, {:word, target} | rest], argv, redirs) do
    parse_cmd_tokens(rest, argv, [{:stdout_write, target} | redirs])
  end

  defp parse_cmd_tokens([{:redir_op, :append}, {:word, target} | rest], argv, redirs) do
    parse_cmd_tokens(rest, argv, [{:stdout_append, target} | redirs])
  end

  defp parse_cmd_tokens(_, _, _), do: :fallback
end
