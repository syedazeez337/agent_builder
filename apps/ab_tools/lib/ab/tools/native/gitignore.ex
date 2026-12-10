defmodule AB.Tools.Native.Gitignore do
  @moduledoc """
  Pure-Elixir `.gitignore` rule parser and ETS-cached matcher (#154).

  Allows `AB.Tools.Native.Search` to respect repository `.gitignore` rules in-process
  without spawning a `git` subprocess. Compiled rules are cached in an ETS table
  keyed by `{path, mtime, size}` with `read_concurrency: true`.
  """

  @table :ab_tools_gitignore_cache
  @max_entries 256
  @max_gitignore_bytes 128 * 1024

  @type rule :: %{
          negated?: boolean(),
          dir_only?: boolean(),
          anchored?: boolean(),
          regex: Regex.t()
        }

  @type t :: [rule()]

  @doc "Loads and compiles `.gitignore` rules for `root_dir` (cached by mtime and size)."
  @spec load(String.t()) :: t()
  def load(root_dir) when is_binary(root_dir) do
    gitignore_path = Path.join(root_dir, ".gitignore")
    ensure_table()

    case File.stat(gitignore_path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}}
      when size > 0 and size <= @max_gitignore_bytes ->
        case :ets.lookup(@table, gitignore_path) do
          [{^gitignore_path, ^mtime, ^size, rules}] ->
            rules

          _ ->
            rules = parse_file(gitignore_path)
            put_cache(gitignore_path, mtime, size, rules)
            rules
        end

      _ ->
        []
    end
  end

  @doc "Returns `true` if `rel_path` (slash-separated, relative to repo root) is ignored."
  @spec ignored?(t(), String.t(), boolean()) :: boolean()
  def ignored?([], _rel_path, _is_dir?), do: false

  def ignored?(rules, rel_path, is_dir?)
      when is_list(rules) and is_binary(rel_path) and is_boolean(is_dir?) do
    basename = Path.basename(rel_path)

    Enum.reduce(rules, false, fn rule, ignored? ->
      if rule.dir_only? and not is_dir? do
        ignored?
      else
        target = if rule.anchored?, do: rel_path, else: basename

        matched? =
          Regex.match?(rule.regex, target) or
            (not rule.anchored? and Regex.match?(rule.regex, rel_path))

        if matched?, do: not rule.negated?, else: ignored?
      end
    end)
  end

  @doc "Parses raw `.gitignore` text into a list of compiled rules."
  @spec parse(String.t()) :: t()
  def parse(content) when is_binary(content) do
    content
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing(&1, "\r"))
    |> Enum.flat_map(&parse_line/1)
  end

  defp parse_file(path) do
    case File.read(path) do
      {:ok, content} -> parse(content)
      {:error, _} -> []
    end
  end

  defp parse_line(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        []

      true ->
        {negated?, rest} =
          case trimmed do
            "!" <> tail -> {true, tail}
            other -> {false, other}
          end

        {dir_only?, rest} =
          if String.ends_with?(rest, "/") do
            {true, String.trim_trailing(rest, "/")}
          else
            {false, rest}
          end

        {leading_slash?, rest} =
          case rest do
            "/" <> tail -> {true, tail}
            other -> {false, other}
          end

        anchored? = leading_slash? or String.contains?(rest, "/")

        if rest == "" do
          []
        else
          case glob_to_regex(rest, anchored?) do
            {:ok, regex} ->
              [%{negated?: negated?, dir_only?: dir_only?, anchored?: anchored?, regex: regex}]

            :error ->
              []
          end
        end
    end
  end

  defp glob_to_regex(pattern, anchored?) do
    body = translate_glob(pattern, [])
    source = if anchored?, do: "\\A" <> body <> "\\z", else: "\\A(?:.*/)?" <> body <> "\\z"

    case Regex.compile(source) do
      {:ok, regex} -> {:ok, regex}
      {:error, _} -> :error
    end
  end

  defp translate_glob("", acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()
  defp translate_glob("**/" <> rest, acc), do: translate_glob(rest, ["(?:.*/)?" | acc])
  defp translate_glob("**" <> rest, acc), do: translate_glob(rest, [".*" | acc])
  defp translate_glob("*" <> rest, acc), do: translate_glob(rest, ["[^/]*" | acc])
  defp translate_glob("?" <> rest, acc), do: translate_glob(rest, ["[^/]" | acc])

  defp translate_glob(<<ch::utf8, rest::binary>>, acc) do
    escaped =
      if ch in [?., ?+, ?^, ?$, ?(, ?), ?[, ?], ?{, ?}, ?|, ?\\] do
        <<"\\", ch::utf8>>
      else
        <<ch::utf8>>
      end

    translate_glob(rest, [escaped | acc])
  end

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      try do
        :ets.new(@table, [:named_table, :public, :set, {:read_concurrency, true}])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp put_cache(path, mtime, size, rules) do
    if :ets.info(@table, :size) >= @max_entries do
      :ets.delete_all_objects(@table)
    end

    :ets.insert(@table, {path, mtime, size, rules})
  rescue
    ArgumentError -> :ok
  end
end
