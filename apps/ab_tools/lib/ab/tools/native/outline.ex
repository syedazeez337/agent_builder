defmodule AB.Tools.Native.Outline do
  @moduledoc """
  Pure-Elixir in-process structural file outline tool backed by `AB.Tools.FileCache` (#154).

  Extracts line-numbered declarations (modules, functions, classes, structs,
  types, headings) from UTF-8 source files in sub-millisecond time without
  spawning an external process.
  """

  @behaviour AB.Tools.Tool

  alias AB.Tools.{Context, FileCache, Tool}
  alias AB.Tools.Native.PathGuard

  @max_file_bytes 512 * 1024
  @max_symbols 200
  @cache_table :ab_tools_outline_cache
  @cache_max_entries 256

  @symbol_regex ~r/^[ \t]*(?:defmodule|defprotocol|defimpl|defmacro|defmacrop|defstruct|defp?|@spec|@callback|class|def|async[ \t]+def|function|export[ \t]+(?:default[ \t]+)?(?:async[ \t]+)?(?:function|class|interface|type|const)|pub[ \t]+(?:async[ \t]+)?(?:fn|struct|enum|trait|mod)|fn|struct|enum|trait|impl|func|type|interface|package|\#{1,4}[ \t]+\S)[^\r\n]*/m

  @doc "Returns the registered tool name (`\"outline\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "outline"

  @doc "Returns the model-facing description of `outline`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Return a compact, line-numbered structural outline (modules, functions, classes, types, headings) of a UTF-8 file."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `outline`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["path"],
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{"type" => "string", "minLength" => 1},
        "max_symbols" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_symbols}
      }
    }
  end

  @doc "Returns `:read` effect class."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Declares `\"path\"` as a path field enforced by `AB.Tools.Policy`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @doc "File content is untrusted external data."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Extracts structural symbols from `path` using `AB.Tools.FileCache`."
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, _deadline) do
    path = Map.fetch!(input, "path")
    max_symbols = Map.get(input, "max_symbols", @max_symbols)

    with {:ok, canonical, stat} <- PathGuard.verify_existing_file(path, context) do
      case lookup_cached_outline(canonical, stat, context) do
        {:ok, total_lines, all_symbols} ->
          symbols = Enum.take(all_symbols, max_symbols)

          {:ok,
           %{
             "path" => PathGuard.display_path(canonical, context.worktree),
             "total_lines" => total_lines,
             "symbols" => symbols,
             "truncated" => length(all_symbols) > max_symbols
           }}

        :miss ->
          with {:ok, redacted} <-
                 FileCache.read_redacted_text(canonical, @max_file_bytes, context) do
            {total_lines, all_symbols} = compute_outline(redacted)
            store_cached_outline(canonical, stat, context, total_lines, all_symbols)
            symbols = Enum.take(all_symbols, max_symbols)

            {:ok,
             %{
               "path" => PathGuard.display_path(canonical, context.worktree),
               "total_lines" => total_lines,
               "symbols" => symbols,
               "truncated" => length(all_symbols) > max_symbols
             }}
          end
      end
    end
  end

  defp compute_outline(redacted) do
    total_lines = count_lines(redacted)
    all_matches = Regex.scan(@symbol_regex, redacted, return: :index)

    {symbols_rev, _, _} =
      Enum.reduce(all_matches, {[], 0, 1}, fn [{offset, len}], {acc, prev_off, prev_line} ->
        delta =
          if offset > prev_off do
            length(:binary.matches(redacted, "\n", scope: {prev_off, offset - prev_off}))
          else
            0
          end

        line_num = prev_line + delta
        raw = binary_part(redacted, offset, min(len, 160))
        {[%{"line" => line_num, "text" => String.trim_trailing(raw)} | acc], offset, line_num}
      end)

    {total_lines, Enum.reverse(symbols_rev)}
  end

  defp lookup_cached_outline(canonical, %File.Stat{mtime: mtime, size: size}, context) do
    if Context.credential_values(context) == [] do
      ensure_cache_table()

      case :ets.lookup(@cache_table, canonical) do
        [{^canonical, ^mtime, ^size, total_lines, symbols}] -> {:ok, total_lines, symbols}
        _ -> :miss
      end
    else
      :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp store_cached_outline(
         canonical,
         %File.Stat{mtime: mtime, size: size},
         context,
         total_lines,
         symbols
       ) do
    if Context.credential_values(context) == [] do
      ensure_cache_table()

      if :ets.info(@cache_table, :size) >= @cache_max_entries do
        :ets.delete_all_objects(@cache_table)
      end

      :ets.insert(@cache_table, {canonical, mtime, size, total_lines, symbols})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp ensure_cache_table do
    if :ets.whereis(@cache_table) == :undefined do
      try do
        :ets.new(@cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp count_lines(""), do: 0

  defp count_lines(bin) do
    newlines = length(:binary.matches(bin, "\n"))
    if String.ends_with?(bin, "\n"), do: newlines, else: newlines + 1
  end
end
