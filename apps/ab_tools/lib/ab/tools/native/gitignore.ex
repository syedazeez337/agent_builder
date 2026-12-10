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

  @type t :: %{
          rules: [rule()],
          fast_dir_regex: Regex.t() | nil,
          fast_file_regex: Regex.t() | nil
        }

  @empty %{rules: [], fast_dir_regex: nil, fast_file_regex: nil}

  @doc "Loads and compiles `.gitignore` rules for `root_dir` (cached by mtime and size)."
  @spec load(String.t()) :: t()
  def load(root_dir) when is_binary(root_dir) do
    gitignore_path = Path.join(root_dir, ".gitignore")
    ensure_table()

    case File.stat(gitignore_path, time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}}
      when size > 0 and size <= @max_gitignore_bytes ->
        case :ets.lookup(@table, gitignore_path) do
          [{^gitignore_path, ^mtime, ^size, compiled}] ->
            compiled

          _ ->
            compiled = parse_file(gitignore_path)
            put_cache(gitignore_path, mtime, size, compiled)
            compiled
        end

      _ ->
        @empty
    end
  end

  @doc "Merges two compiled `.gitignore` rule sets."
  @spec merge(t(), t()) :: t()
  def merge(%{rules: []}, b), do: b
  def merge(a, %{rules: []}), do: a
  def merge(%{rules: a}, %{rules: b}), do: compile_rules(a ++ b)

  @doc "Returns `true` if `rel_path` (slash-separated, relative to repo root) is ignored."
  @spec ignored?(t() | [rule()], String.t(), boolean()) :: boolean()
  def ignored?(%{rules: []}, _rel_path, _is_dir?), do: false
  def ignored?([], _rel_path, _is_dir?), do: false

  def ignored?(%{fast_dir_regex: %Regex{} = re}, rel_path, true) when is_binary(rel_path) do
    Regex.match?(re, rel_path)
  end

  def ignored?(%{fast_file_regex: %Regex{} = re}, rel_path, false) when is_binary(rel_path) do
    Regex.match?(re, rel_path)
  end

  def ignored?(%{rules: rules}, rel_path, is_dir?) do
    ignored?(rules, rel_path, is_dir?)
  end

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

  @doc "Parses raw `.gitignore` text into a compiled rule set."
  @spec parse(String.t()) :: t()
  def parse(content) when is_binary(content) do
    rules =
      content
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.flat_map(&parse_line/1)

    compile_rules(rules)
  end

  defp compile_rules([]), do: @empty

  defp compile_rules(rules) do
    has_negation? = Enum.any?(rules, & &1.negated?)

    if has_negation? do
      %{rules: rules, fast_dir_regex: nil, fast_file_regex: nil}
    else
      dir_sources = Enum.map(rules, &Regex.source(&1.regex))

      file_sources =
        rules
        |> Enum.reject(& &1.dir_only?)
        |> Enum.map(&Regex.source(&1.regex))

      %{
        rules: rules,
        fast_dir_regex: combine_sources(dir_sources),
        fast_file_regex: combine_sources(file_sources)
      }
    end
  end

  defp combine_sources([]), do: nil

  defp combine_sources(sources) do
    combined = "(?:" <> Enum.join(sources, "|") <> ")"

    case Regex.compile(combined) do
      {:ok, re} -> re
      {:error, _} -> nil
    end
  end

  defp parse_file(path) do
    case File.read(path) do
      {:ok, content} -> parse(content)
      {:error, _} -> @empty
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
