defmodule AB.Tools.Native.Diff do
  @moduledoc """
  Pure-Elixir in-process unified diff tool backed by `AB.Tools.FileCache` (#154).

  Computes a line-level Myers diff (`List.myers_difference/2`) between two files
  in sub-millisecond time without spawning `git diff` or `diff`.
  """

  @behaviour AB.Tools.Tool

  alias AB.Tools.{Context, FileCache, Tool}
  alias AB.Tools.Native.PathGuard

  @max_file_bytes 256 * 1024
  @max_diff_bytes 64 * 1024
  @cache_table :ab_tools_diff_cache
  @cache_max_entries 128

  @doc "Returns the registered tool name (`\"diff\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "diff"

  @doc "Returns the model-facing description of `diff`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Compute a compact unified line diff between two UTF-8 files in the worktree."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `diff`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["path_a", "path_b"],
      "additionalProperties" => false,
      "properties" => %{
        "path_a" => %{"type" => "string", "minLength" => 1},
        "path_b" => %{"type" => "string", "minLength" => 1}
      }
    }
  end

  @doc "Returns `:read` effect class."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Declares `path_a` and `path_b` as path fields enforced by `AB.Tools.Policy`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path_a", "path_b"]

  @doc "Diff output is untrusted external data."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Computes a unified diff between `path_a` and `path_b`."
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, _deadline) do
    path_a = Map.fetch!(input, "path_a")
    path_b = Map.fetch!(input, "path_b")

    with {:ok, canon_a, stat_a} <- PathGuard.verify_existing_file(path_a, context),
         {:ok, canon_b, stat_b} <- PathGuard.verify_existing_file(path_b, context) do
      case lookup_cached_diff(canon_a, stat_a, canon_b, stat_b, context) do
        {:ok, identical?, out, truncated?} ->
          {:ok,
           %{
             "path_a" => PathGuard.display_path(canon_a, context.worktree),
             "path_b" => PathGuard.display_path(canon_b, context.worktree),
             "identical" => identical?,
             "diff" => out,
             "truncated" => truncated?
           }}

        :miss ->
          with {:ok, red_a} <- FileCache.read_redacted_text(canon_a, @max_file_bytes, context),
               {:ok, red_b} <- FileCache.read_redacted_text(canon_b, @max_file_bytes, context) do
            lines_a = :binary.split(red_a, "\n", [:global])
            lines_b = :binary.split(red_b, "\n", [:global])
            diff_lines = compute_fast_diff(lines_a, lines_b)

            raw = Enum.join(diff_lines, "\n")
            truncated? = byte_size(raw) > @max_diff_bytes
            out = if truncated?, do: binary_part(raw, 0, @max_diff_bytes), else: raw
            identical? = diff_lines == []

            store_cached_diff(
              canon_a,
              stat_a,
              canon_b,
              stat_b,
              context,
              identical?,
              out,
              truncated?
            )

            {:ok,
             %{
               "path_a" => PathGuard.display_path(canon_a, context.worktree),
               "path_b" => PathGuard.display_path(canon_b, context.worktree),
               "identical" => identical?,
               "diff" => out,
               "truncated" => truncated?
             }}
          end
      end
    end
  end

  defp lookup_cached_diff(canon_a, stat_a, canon_b, stat_b, context) do
    if Context.credential_values(context) == [] do
      ensure_cache_table()
      key = {canon_a, canon_b}
      sig = {stat_a.mtime, stat_a.size, stat_b.mtime, stat_b.size}

      case :ets.lookup(@cache_table, key) do
        [{^key, ^sig, identical?, out, truncated?}] -> {:ok, identical?, out, truncated?}
        _ -> :miss
      end
    else
      :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp store_cached_diff(canon_a, stat_a, canon_b, stat_b, context, identical?, out, truncated?) do
    if Context.credential_values(context) == [] do
      ensure_cache_table()

      if :ets.info(@cache_table, :size) >= @cache_max_entries do
        :ets.delete_all_objects(@cache_table)
      end

      key = {canon_a, canon_b}
      sig = {stat_a.mtime, stat_a.size, stat_b.mtime, stat_b.size}
      :ets.insert(@cache_table, {key, sig, identical?, out, truncated?})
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

  defp compute_fast_diff(lines_a, lines_b) when lines_a == lines_b, do: []

  defp compute_fast_diff(lines_a, lines_b) do
    # Strip common prefix/suffix in O(N) before running Myers diff (#154).
    {mid_a, mid_b} = strip_common_prefix(lines_a, lines_b)
    {mid_a, mid_b} = strip_common_suffix(mid_a, mid_b)

    List.myers_difference(mid_a, mid_b)
    |> Enum.flat_map(fn
      {:eq, _} -> []
      {:del, removed} -> Enum.map(removed, &("-" <> &1))
      {:ins, added} -> Enum.map(added, &("+" <> &1))
    end)
  end

  defp strip_common_prefix([h | ta], [h | tb]), do: strip_common_prefix(ta, tb)
  defp strip_common_prefix(a, b), do: {a, b}

  defp strip_common_suffix(a, b) do
    {ra, rb} = strip_common_prefix(Enum.reverse(a), Enum.reverse(b))
    {Enum.reverse(ra), Enum.reverse(rb)}
  end
end
