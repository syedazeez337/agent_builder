defmodule AB.Index.Ingest do
  @moduledoc """
  Cross-platform repository walker with `.gitignore` support, exclusion lists,
  and binary/minified file guards (W8, W9, W11).

  All returned relative paths use forward slashes and are verified to stay
  within the repository root via `AB.Platform.Path.inside?/2`.
  """

  alias AB.Platform.Files
  alias AB.Platform.Path, as: PlatformPath

  @default_excluded_dirs MapSet.new([
                           ".git",
                           "_build",
                           "deps",
                           "node_modules",
                           ".ab_index",
                           ".ab_bench_index",
                           ".elixir_ls",
                           ".worktrees",
                           "tmp"
                         ])

  @default_max_file_bytes 1_048_576
  @default_max_line_length 4_096

  @type walk_option ::
          {:exclude_dirs, [String.t()]}
          | {:extensions, [String.t()] | :all}
          | {:respect_gitignore, boolean()}
          | {:max_file_bytes, pos_integer()}

  @type file_entry :: %{
          rel_path: String.t(),
          abs_path: String.t(),
          language: :elixir | :erlang | :other
        }

  @doc """
  Lists indexable source files under `root`, sorted deterministically by relative path.
  """
  @spec list_files(Path.t(), [walk_option()]) :: {:ok, [file_entry()]} | {:error, term()}
  def list_files(root, opts \\ []) when is_binary(root) and is_list(opts) do
    with {:ok, norm_root} <- PlatformPath.normalize(root),
         true <- File.dir?(norm_root) || {:error, :not_a_directory} do
      extra_excludes = Keyword.get(opts, :exclude_dirs, [])
      excluded_dirs = Enum.reduce(extra_excludes, @default_excluded_dirs, &MapSet.put(&2, &1))
      extensions = Keyword.get(opts, :extensions, [".ex", ".exs", ".erl", ".hrl"])
      respect_gitignore? = Keyword.get(opts, :respect_gitignore, true)

      gitignore_rules =
        if respect_gitignore? do
          load_gitignore(norm_root)
        else
          []
        end

      files =
        walk_dir(norm_root, "", excluded_dirs, gitignore_rules, extensions, [])
        |> Enum.sort_by(& &1.rel_path)

      {:ok, files}
    end
  end

  @doc """
  Reads a source file safely, rejecting binary files (NUL bytes or invalid UTF-8),
  oversized files, or minified single-line files (W9).
  """
  @spec read_source(Path.t(), keyword()) ::
          {:ok, binary()}
          | {:skip, :binary | :too_large | :minified}
          | {:error, term()}
  def read_source(abs_path, opts \\ []) when is_binary(abs_path) do
    max_bytes = Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)
    max_line_len = Keyword.get(opts, :max_line_length, @default_max_line_length)

    case File.stat(abs_path) do
      {:ok, %{size: size}} when size > max_bytes ->
        {:skip, :too_large}

      {:ok, %{type: :regular}} ->
        case Files.read(abs_path, retries: 2) do
          {:ok, bytes} ->
            cond do
              byte_size(bytes) > max_bytes ->
                {:skip, :too_large}

              not text_binary?(bytes) ->
                {:skip, :binary}

              minified?(bytes, max_line_len) ->
                {:skip, :minified}

              true ->
                {:ok, bytes}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, _other} ->
        {:skip, :binary}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Detects language from file extension."
  @spec language_for(String.t()) :: :elixir | :erlang | :other
  def language_for(path) when is_binary(path) do
    case String.downcase(Path.extname(path)) do
      ext when ext in [".ex", ".exs"] -> :elixir
      ext when ext in [".erl", ".hrl"] -> :erlang
      _ -> :other
    end
  end

  @doc "Returns true when `bytes` is valid UTF-8 with no NUL bytes."
  @spec text_binary?(binary()) :: boolean()
  def text_binary?(bytes) when is_binary(bytes) do
    String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch
  end

  defp minified?(bytes, max_line_len) when byte_size(bytes) <= max_line_len, do: false

  defp minified?(bytes, max_line_len) do
    sample = binary_part(bytes, 0, min(byte_size(bytes), max_line_len * 2))

    case :binary.match(sample, "\n") do
      :nomatch -> true
      {pos, _} -> pos > max_line_len
    end
  end

  defp walk_dir(root, rel_dir, excluded_dirs, gitignore_rules, extensions, acc) do
    abs_dir = if rel_dir == "", do: root, else: Path.join(root, rel_dir)

    case File.ls(abs_dir) do
      {:ok, entries} ->
        Enum.reduce(entries, acc, fn name, inner_acc ->
          rel_path = if rel_dir == "", do: name, else: rel_dir <> "/" <> name
          abs_path = Path.join(abs_dir, name)

          cond do
            MapSet.member?(excluded_dirs, name) ->
              inner_acc

            ignored?(rel_path, name, gitignore_rules) ->
              inner_acc

            File.dir?(abs_path) ->
              walk_dir(root, rel_path, excluded_dirs, gitignore_rules, extensions, inner_acc)

            extension_allowed?(name, extensions) ->
              if inside_root?(root, abs_path) do
                [
                  %{rel_path: rel_path, abs_path: abs_path, language: language_for(name)}
                  | inner_acc
                ]
              else
                inner_acc
              end

            true ->
              inner_acc
          end
        end)

      {:error, _reason} ->
        acc
    end
  end

  defp inside_root?(root, abs_path) do
    case PlatformPath.within?(root, abs_path) do
      {:ok, true} -> true
      _ -> false
    end
  end

  defp extension_allowed?(_name, :all), do: true

  defp extension_allowed?(name, extensions) when is_list(extensions) do
    ext = String.downcase(Path.extname(name))
    ext in extensions
  end

  defp load_gitignore(root) do
    gitignore_path = Path.join(root, ".gitignore")

    case Files.read(gitignore_path, retries: 0) do
      {:ok, content} ->
        content
        |> String.split(["\r\n", "\n"])
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> Enum.flat_map(&compile_gitignore_rule/1)

      {:error, _} ->
        []
    end
  end

  defp compile_gitignore_rule(pattern) do
    {negated?, raw} =
      if String.starts_with?(pattern, "!") do
        {true, String.trim_leading(pattern, "!")}
      else
        {false, pattern}
      end

    trimmed = raw |> String.trim_leading("/") |> String.trim_trailing("/")

    if trimmed == "" do
      []
    else
      regex_str =
        trimmed
        |> Regex.escape()
        |> String.replace("\\*\\*", ".*")
        |> String.replace("\\*", "[^/]*")
        |> String.replace("\\?", "[^/]")

      anchored? = String.contains?(raw, "/")

      regex =
        if anchored? do
          Regex.compile!("^" <> regex_str <> "(/.*)?$")
        else
          Regex.compile!("(^|/)" <> regex_str <> "(/.*)?$")
        end

      [%{negated?: negated?, regex: regex}]
    end
  rescue
    _ -> []
  end

  defp ignored?(_rel_path, _name, []), do: false

  defp ignored?(rel_path, _name, rules) do
    Enum.reduce(rules, false, fn %{negated?: negated?, regex: regex}, acc ->
      if Regex.match?(regex, rel_path), do: not negated?, else: acc
    end)
  end
end
