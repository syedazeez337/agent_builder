defmodule AB.Source.Lexer do
  @moduledoc """
  Pure-Elixir, lossless syntax lexers for Rung 21.

  Supports Elixir, Erlang, EEx/HEEx, HTML, JSON, diff, SQL, C, JavaScript,
  and a plain-text fallback. Concatenating token texts always reproduces the
  exact original input bytes.
  """

  @type language ::
          :elixir | :erlang | :heex | :html | :json | :diff | :sql | :c | :javascript | :text

  @type token_type ::
          :keyword
          | :string
          | :comment
          | :number
          | :atom
          | :module
          | :operator
          | :tag
          | :attr
          | :diff_add
          | :diff_del
          | :diff_hunk
          | :text

  @type token :: {token_type(), binary()}

  @elixir_keywords MapSet.new(~w(
    def defp defmacro defmacrop defmodule defprotocol defimpl defstruct defguard defguardp
    defdelegate defexception do end fn if unless else case cond with for try catch rescue
    after receive raise throw alias import require use quote unquote when in and or not
    true false nil
  ))

  @erlang_keywords MapSet.new(~w(
    after and andalso band begin bnot bor bsl bsr bxor case catch cond div end fun if let
    not of or orelse receive rem try when xor true false
  ))

  @sql_keywords MapSet.new(~w(
    select from where join left right inner outer on group by order limit offset insert into
    values update set delete create table drop alter index primary key foreign references
    not null default as and or in is like distinct union all having case when then else end
  ))

  @c_keywords MapSet.new(~w(
    auto break case char const continue default do double else enum extern float for goto if
    inline int long register return short signed sizeof static struct switch typedef union
    unsigned void volatile while true false NULL
  ))

  @js_keywords MapSet.new(~w(
    async await break case catch class const continue debugger default delete do else export
    extends finally for from function if import in instanceof let new of return static super
    switch this throw try typeof var void while with yield true false null undefined
  ))

  @doc "Detects a supported lexer language from a file path or extension."
  @spec detect_language(String.t()) :: language()
  def detect_language(path) when is_binary(path) do
    case String.downcase(Path.extname(path)) do
      ext when ext in [".ex", ".exs"] -> :elixir
      ext when ext in [".erl", ".hrl"] -> :erlang
      ext when ext in [".eex", ".heex", ".leex"] -> :heex
      ext when ext in [".html", ".htm", ".xml", ".svg"] -> :html
      ".json" -> :json
      ext when ext in [".diff", ".patch"] -> :diff
      ".sql" -> :sql
      ext when ext in [".c", ".h"] -> :c
      ext when ext in [".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx"] -> :javascript
      _ -> :text
    end
  end

  @doc "Tokenizes a single line (without trailing newline) for `language`."
  @spec tokenize_line(binary(), language()) :: [token()]
  def tokenize_line("", _lang), do: []
  def tokenize_line(line, :text) when is_binary(line), do: [{:text, line}]

  def tokenize_line(line, :diff) when is_binary(line) do
    cond do
      String.starts_with?(line, "@@") -> [{:diff_hunk, line}]
      String.starts_with?(line, "+++") or String.starts_with?(line, "---") -> [{:keyword, line}]
      String.starts_with?(line, "+") -> [{:diff_add, line}]
      String.starts_with?(line, "-") -> [{:diff_del, line}]
      true -> [{:text, line}]
    end
  end

  def tokenize_line(line, :html) when is_binary(line) do
    scan_html(line, []) |> Enum.reverse() |> merge_adjacent()
  end

  def tokenize_line(line, :heex) when is_binary(line) do
    scan_heex(line, []) |> Enum.reverse() |> merge_adjacent()
  end

  def tokenize_line(line, :json) when is_binary(line) do
    scan_json(line, []) |> Enum.reverse() |> merge_adjacent()
  end

  def tokenize_line(line, lang)
      when is_binary(line) and lang in [:elixir, :erlang, :sql, :c, :javascript] do
    scan_code(line, lang, []) |> Enum.reverse() |> merge_adjacent()
  end

  @doc "Tokenizes a full multi-line binary, returning a list of per-line token lists."
  @spec tokenize_lines([binary()], language()) :: [[token()]]
  def tokenize_lines(lines, language) when is_list(lines) do
    Enum.map(lines, &tokenize_line(&1, language))
  end

  # --- Code scanner (Elixir, Erlang, SQL, C, JS) ---

  defp scan_code(<<>>, _lang, acc), do: acc

  # Line comments
  defp scan_code(<<"#", _::binary>> = rest, :elixir, acc), do: [{:comment, rest} | acc]
  defp scan_code(<<"%", _::binary>> = rest, :erlang, acc), do: [{:comment, rest} | acc]
  defp scan_code(<<"--", _::binary>> = rest, :sql, acc), do: [{:comment, rest} | acc]

  defp scan_code(<<"//", _::binary>> = rest, lang, acc) when lang in [:c, :javascript],
    do: [{:comment, rest} | acc]

  # Block comment on single line /* ... */
  defp scan_code(<<"/*", rest::binary>>, lang, acc) when lang in [:c, :javascript, :sql] do
    case :binary.match(rest, "*/") do
      {pos, 2} ->
        chunk = "/*" <> binary_part(rest, 0, pos + 2)
        tail = binary_part(rest, pos + 2, byte_size(rest) - pos - 2)
        scan_code(tail, lang, [{:comment, chunk} | acc])

      :nomatch ->
        [{:comment, "/*" <> rest} | acc]
    end
  end

  # Preprocessor directive in C or attribute in Elixir/Erlang
  defp scan_code(<<"#", rest::binary>>, :c, acc) do
    {word, tail} = take_ident(rest)
    scan_code(tail, :c, [{:keyword, "#" <> word} | acc])
  end

  defp scan_code(<<"@", rest::binary>>, :elixir, acc) do
    {word, tail} = take_ident(rest)

    if word != "" do
      scan_code(tail, :elixir, [{:attr, "@" <> word} | acc])
    else
      scan_code(rest, :elixir, [{:operator, "@"} | acc])
    end
  end

  # Strings
  defp scan_code(<<"\"", rest::binary>>, lang, acc) do
    {str, tail} = take_quoted(rest, ?", "\"")
    scan_code(tail, lang, [{:string, str} | acc])
  end

  defp scan_code(<<"'", rest::binary>>, lang, acc)
       when lang in [:sql, :c, :javascript, :elixir] do
    {str, tail} = take_quoted(rest, ?', "'")
    scan_code(tail, lang, [{:string, str} | acc])
  end

  # Elixir atoms (:foo)
  defp scan_code(<<":", c, _::binary>> = bin, :elixir, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ do
    <<":", rest::binary>> = bin
    {word, tail} = take_ident(rest)
    scan_code(tail, :elixir, [{:atom, ":" <> word} | acc])
  end

  # Numbers
  defp scan_code(<<c, _::binary>> = bin, lang, acc) when c in ?0..?9 do
    {num, tail} = take_number(bin)
    scan_code(tail, lang, [{:number, num} | acc])
  end

  # Identifiers / keywords / modules
  defp scan_code(<<c, _::binary>> = bin, lang, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {word, tail} = take_ident(bin)
    type = classify_ident(word, lang)
    scan_code(tail, lang, [{type, word} | acc])
  end

  # Whitespace
  defp scan_code(<<c, _::binary>> = bin, lang, acc) when c in [?\s, ?\t] do
    {ws, tail} = take_whitespace(bin)
    scan_code(tail, lang, [{:text, ws} | acc])
  end

  # Operators & punctuation
  defp scan_code(<<c, rest::binary>>, lang, acc)
       when c in [?=, ?+, ?-, ?*, ?/, ?<, ?>, ?!, ?|, ?&, ?^, ?:, ?., ?,, ?(, ?), ?[, ?], ?{, ?}] do
    scan_code(rest, lang, [{:operator, <<c>>} | acc])
  end

  # Fallback single UTF-8 char or byte
  defp scan_code(bin, lang, acc) do
    case String.next_grapheme(bin) do
      {ch, rest} -> scan_code(rest, lang, [{:text, ch} | acc])
      nil -> acc
    end
  end

  defp classify_ident(word, :elixir) do
    cond do
      MapSet.member?(@elixir_keywords, word) -> :keyword
      match?(<<c, _::binary>> when c in ?A..?Z, word) -> :module
      true -> :text
    end
  end

  defp classify_ident(word, :erlang) do
    if MapSet.member?(@erlang_keywords, word), do: :keyword, else: :text
  end

  defp classify_ident(word, :sql) do
    if MapSet.member?(@sql_keywords, String.downcase(word)), do: :keyword, else: :text
  end

  defp classify_ident(word, :c) do
    if MapSet.member?(@c_keywords, word), do: :keyword, else: :text
  end

  defp classify_ident(word, :javascript) do
    if MapSet.member?(@js_keywords, word), do: :keyword, else: :text
  end

  # --- JSON scanner ---

  defp scan_json(<<>>, acc), do: acc

  defp scan_json(<<"\"", rest::binary>>, acc) do
    {str, tail} = take_quoted(rest, ?", "\"")

    type =
      case String.trim_leading(tail) do
        <<":", _::binary>> -> :attr
        _ -> :string
      end

    scan_json(tail, [{type, str} | acc])
  end

  defp scan_json(<<c, _::binary>> = bin, acc) when c in ?0..?9 or c == ?- do
    {num, tail} = take_number(bin)
    scan_json(tail, [{:number, num} | acc])
  end

  defp scan_json(<<"true", rest::binary>>, acc), do: scan_json(rest, [{:keyword, "true"} | acc])
  defp scan_json(<<"false", rest::binary>>, acc), do: scan_json(rest, [{:keyword, "false"} | acc])
  defp scan_json(<<"null", rest::binary>>, acc), do: scan_json(rest, [{:keyword, "null"} | acc])

  defp scan_json(<<c, rest::binary>>, acc) when c in [?{, ?}, ?[, ?], ?:, ?,] do
    scan_json(rest, [{:operator, <<c>>} | acc])
  end

  defp scan_json(<<c, rest::binary>>, acc), do: scan_json(rest, [{:text, <<c>>} | acc])

  # --- HTML & HEEx scanners ---

  defp scan_html(<<>>, acc), do: acc

  defp scan_html(<<"<!--", rest::binary>>, acc) do
    case :binary.match(rest, "-->") do
      {pos, 3} ->
        chunk = "<!--" <> binary_part(rest, 0, pos + 3)
        tail = binary_part(rest, pos + 3, byte_size(rest) - pos - 3)
        scan_html(tail, [{:comment, chunk} | acc])

      :nomatch ->
        [{:comment, "<!--" <> rest} | acc]
    end
  end

  defp scan_html(<<"<", rest::binary>>, acc) do
    case :binary.match(rest, ">") do
      {pos, 1} ->
        tag = "<" <> binary_part(rest, 0, pos + 1)
        tail = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
        scan_html(tail, [{:tag, tag} | acc])

      :nomatch ->
        [{:tag, "<" <> rest} | acc]
    end
  end

  defp scan_html(bin, acc) do
    case :binary.match(bin, "<") do
      {pos, 1} ->
        text = binary_part(bin, 0, pos)
        tail = binary_part(bin, pos, byte_size(bin) - pos)
        scan_html(tail, [{:text, text} | acc])

      :nomatch ->
        [{:text, bin} | acc]
    end
  end

  defp scan_heex(<<>>, acc), do: acc

  defp scan_heex(<<"<%", rest::binary>>, acc) do
    case :binary.match(rest, "%>") do
      {pos, 2} ->
        expr = "<%" <> binary_part(rest, 0, pos + 2)
        tail = binary_part(rest, pos + 2, byte_size(rest) - pos - 2)
        scan_heex(tail, [{:keyword, expr} | acc])

      :nomatch ->
        [{:keyword, "<%" <> rest} | acc]
    end
  end

  defp scan_heex(<<"<", rest::binary>>, acc) do
    case :binary.match(rest, ">") do
      {pos, 1} ->
        tag = "<" <> binary_part(rest, 0, pos + 1)
        tail = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
        scan_heex(tail, [{:tag, tag} | acc])

      :nomatch ->
        [{:tag, "<" <> rest} | acc]
    end
  end

  defp scan_heex(bin, acc) do
    case :binary.match(bin, ["<%", "<"]) do
      {pos, _} ->
        text = binary_part(bin, 0, pos)
        tail = binary_part(bin, pos, byte_size(bin) - pos)
        scan_heex(tail, [{:text, text} | acc])

      :nomatch ->
        [{:text, bin} | acc]
    end
  end

  # --- Helpers ---

  defp take_ident(bin), do: take_while(bin, 0, &ident_char?/1)
  defp take_whitespace(bin), do: take_while(bin, 0, &(&1 in [?\s, ?\t]))

  defp take_number(bin) do
    take_while(bin, 0, fn c ->
      c in ?0..?9 or c in [?., ?_, ?x, ?X, ?e, ?E, ?a, ?b, ?c, ?d, ?f, ?A, ?B, ?C, ?D, ?F, ?-]
    end)
  end

  defp take_while(bin, pos, pred) when pos < byte_size(bin) do
    if pred.(:binary.at(bin, pos)) do
      take_while(bin, pos + 1, pred)
    else
      {binary_part(bin, 0, pos), binary_part(bin, pos, byte_size(bin) - pos)}
    end
  end

  defp take_while(bin, pos, _pred) do
    {binary_part(bin, 0, pos), ""}
  end

  defp ident_char?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ??, ?!]

  defp take_quoted(bin, quote_byte, prefix) do
    {len, rest} = scan_quoted(bin, quote_byte, 0, byte_size(bin))
    {prefix <> binary_part(bin, 0, len), rest}
  end

  defp scan_quoted(_bin, _q, pos, size) when pos >= size, do: {size, ""}

  defp scan_quoted(bin, q, pos, size) do
    case :binary.at(bin, pos) do
      ?\\ when pos + 1 < size ->
        scan_quoted(bin, q, pos + 2, size)

      ^q ->
        {pos + 1, binary_part(bin, pos + 1, size - pos - 1)}

      _ ->
        scan_quoted(bin, q, pos + 1, size)
    end
  end

  defp merge_adjacent([]), do: []

  defp merge_adjacent([{type, a}, {type, b} | rest]) do
    merge_adjacent([{type, a <> b} | rest])
  end

  defp merge_adjacent([head | rest]), do: [head | merge_adjacent(rest)]
end
