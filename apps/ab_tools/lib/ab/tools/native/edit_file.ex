defmodule AB.Tools.Native.EditFile do
  @moduledoc """
  Native `edit_file` tool for snapshot-checked, line-ending-preserving edits.

  Supports two mutually exclusive edit modes:

    * Exact string replacement via `"old_string"` and `"new_string"` (with
      optional `"replace_all"`).
    * Line range replacement via 1-based inclusive `"start_line"`, `"end_line"`,
      and `"new_string"`.

  Edits to the same canonical path are serialized inside the BEAM via
  `AB.Tools.Native.PathLock`, file reads and replacement outputs are bounded
  before allocation, and the snapshot tag is re-checked immediately before
  publishing through `AB.Platform.Files.write/2`. If the snapshot does not
  match, returns `{:error, :stale_snapshot}` without changing the file.
  """

  @behaviour AB.Tools.Tool

  alias AB.Observe.Clock
  alias AB.Platform.Files
  alias AB.Tools.{Context, FileCache, Tool}
  alias AB.Tools.Native.{Hashline, Lines, PathGuard, PathLock}

  @default_max_file_bytes 2 * 1024 * 1024

  @doc "Returns the registered tool name (`\"edit_file\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "edit_file"

  @doc "Returns the model-facing description of `edit_file`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Edit an existing UTF-8 file. Prefer exact string replacement (path + old_string + new_string) " <>
      "or an atomic edits list (path + edits: [{old_string, new_string}]) for multiple changes in one file. " <>
      "Omit snapshot unless you copied the exact snapshot tag from read_file. Preserves line endings."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `edit_file`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{"type" => "string", "minLength" => 1},
        "snapshot" => %{"type" => "string", "minLength" => 1},
        "old_string" => %{"type" => "string", "minLength" => 1},
        "new_string" => %{"type" => "string"},
        "start_line" => %{"type" => "integer", "minimum" => 1},
        "end_line" => %{"type" => "integer", "minimum" => 1},
        "start_anchor" => %{"type" => "string", "minLength" => 4},
        "end_anchor" => %{"type" => "string", "minLength" => 4},
        "replace_all" => %{"type" => "boolean"},
        "edits" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 32,
          "items" => %{
            "type" => "object",
            "required" => ["old_string", "new_string"],
            "additionalProperties" => false,
            "properties" => %{
              "path" => %{"type" => "string", "minLength" => 1},
              "old_string" => %{"type" => "string", "minLength" => 1},
              "new_string" => %{"type" => "string"},
              "replace_all" => %{"type" => "boolean"}
            }
          }
        }
      }
    }
  end

  @doc "Returns the effect class (`:write`)."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :write

  @doc "Returns the path fields enforced by `AB.Tools.Policy` (`[\"path\"]`)."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @doc "Returns `false` because `edit_file` returns structured write metadata only."
  @spec untrusted_output?() :: boolean()
  @impl AB.Tools.Tool
  def untrusted_output?, do: false

  @doc """
  Serializes on the canonical target path, verifies the snapshot tag, applies
  the edit while preserving line endings, re-checks the snapshot immediately
  before publishing, and writes atomically via `AB.Platform.Files.write/2`.
  """
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    path = Map.get(input, "path")
    snapshot = Map.get(input, "snapshot")
    max_bytes = max_file_bytes(context)

    with :ok <- check_deadline(context.clock, deadline),
         {:ok, mode} <- parse_edit_mode(input) do
      case mode do
        {:multi, edits} ->
          if multi_file_edits?(edits, path) do
            perform_multi_file_edit(edits, path, max_bytes, context, deadline)
          else
            if is_binary(path) and path != "" do
              with {:ok, canonical, stat} <- PathGuard.verify_existing_file(path, context),
                   :ok <- check_size(stat.size, max_bytes) do
                PathLock.with_lock(canonical, deadline, context.clock, fn ->
                  perform_locked_edit(
                    path,
                    canonical,
                    snapshot,
                    mode,
                    max_bytes,
                    context,
                    deadline
                  )
                end)
              end
            else
              {:error, :invalid_edit_mode}
            end
          end

        _other ->
          if is_binary(path) and path != "" do
            with {:ok, canonical, stat} <- PathGuard.verify_existing_file(path, context),
                 :ok <- check_size(stat.size, max_bytes) do
              PathLock.with_lock(canonical, deadline, context.clock, fn ->
                perform_locked_edit(path, canonical, snapshot, mode, max_bytes, context, deadline)
              end)
            end
          else
            {:error, :invalid_edit_mode}
          end
      end
    end
  end

  defp multi_file_edits?(edits, default_path) do
    explicit_paths =
      edits
      |> Enum.map(&Map.get(&1, "path"))
      |> Enum.reject(&is_nil/1)

    paths =
      edits
      |> Enum.map(fn e -> Map.get(e, "path") || default_path end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    length(paths) > 1 or
      (is_nil(default_path) and paths != []) or
      (explicit_paths != [] and Enum.any?(explicit_paths, &(&1 != default_path)))
  end

  defp perform_multi_file_edit(edits, default_path, max_bytes, context, deadline) do
    grouped =
      Enum.reduce_while(edits, {:ok, %{}}, fn edit, {:ok, acc} ->
        case Map.get(edit, "path") || default_path do
          p when is_binary(p) and p != "" ->
            {:cont, {:ok, Map.update(acc, p, [edit], &(&1 ++ [edit]))}}

          _ ->
            {:halt, {:error, :invalid_edit_mode}}
        end
      end)

    with {:ok, by_path} <- grouped,
         {:ok, verified} <- verify_all_targets(by_path, max_bytes, context) do
      # Acquire locks in lexicographical canonical-path order (deadlock-free, #147).
      sorted = Enum.sort_by(verified, fn {canonical, _p, _edits} -> canonical end)

      with_sorted_locks(sorted, deadline, context.clock, fn ->
        stage_and_commit_multi(sorted, max_bytes, context, deadline)
      end)
    end
  end

  defp verify_all_targets(by_path, max_bytes, context) do
    Enum.reduce_while(by_path, {:ok, []}, fn {raw_path, file_edits}, {:ok, acc} ->
      with {:ok, canonical, stat} <- PathGuard.verify_existing_file(raw_path, context),
           :ok <- check_size(stat.size, max_bytes) do
        {:cont, {:ok, [{canonical, raw_path, file_edits} | acc]}}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp with_sorted_locks([], _deadline, _clock, fun), do: fun.()

  defp with_sorted_locks([{canonical, _, _} | rest], deadline, clock, fun) do
    PathLock.with_lock(canonical, deadline, clock, fn ->
      with_sorted_locks(rest, deadline, clock, fun)
    end)
  end

  defp stage_and_commit_multi(sorted, max_bytes, context, deadline) do
    staged =
      Enum.reduce_while(sorted, {:ok, []}, fn {canonical, raw_path, file_edits}, {:ok, acc} ->
        with :ok <- check_deadline(context.clock, deadline),
             :ok <- reverify_canonical(raw_path, canonical, context),
             {:ok, current_bytes} <- FileCache.read_bounded(canonical, max_bytes),
             :ok <- ensure_text(current_bytes),
             {:ok, updated_bytes, count} <-
               apply_edit(current_bytes, {:multi, file_edits}, max_bytes),
             :ok <- check_size(byte_size(updated_bytes), max_bytes),
             :ok <- check_syntax_gate(canonical, current_bytes, updated_bytes, context.worktree) do
          {:cont, {:ok, [{canonical, current_bytes, updated_bytes, count} | acc]}}
        else
          err -> {:halt, err}
        end
      end)

    with {:ok, ready_rev} <- staged do
      ready = Enum.reverse(ready_rev)

      Enum.reduce_while(ready, {:ok, [], []}, fn {canonical, orig_bytes, updated_bytes, count},
                                                 {:ok, acc, written} ->
        case Files.write(canonical, updated_bytes) do
          {:ok, _} ->
            FileCache.invalidate(canonical)
            _ = AB.Index.Store.invalidate_path(context.worktree, canonical)

            entry = %{
              "path" => PathGuard.display_path(canonical, context.worktree),
              "snapshot" => Lines.snapshot_tag(updated_bytes),
              "bytes_written" => byte_size(updated_bytes),
              "replacements" => count
            }

            {:cont,
             {:ok, [maybe_attach_diagnostics(entry, canonical) | acc],
              [{canonical, orig_bytes} | written]}}

          err ->
            # Best-effort transactional rollback of any files already committed in this batch.
            Enum.each(written, fn {prev_path, prev_bytes} ->
              _ = Files.write(prev_path, prev_bytes)
              FileCache.invalidate(prev_path)
              _ = AB.Index.Store.invalidate_path(context.worktree, prev_path)
            end)

            {:halt, err}
        end
      end)
      |> case do
        {:ok, results, _written} ->
          files = Enum.reverse(results)
          total_rep = Enum.reduce(files, 0, &(&1["replacements"] + &2))
          {:ok, %{"files" => files, "replacements" => total_rep}}

        err ->
          err
      end
    end
  end

  defp perform_locked_edit(path, canonical, snapshot, mode, max_bytes, context, deadline) do
    with :ok <- check_deadline(context.clock, deadline),
         :ok <- reverify_canonical(path, canonical, context),
         {:ok, current_bytes} <- FileCache.read_bounded(canonical, max_bytes),
         {:ok, effective_snapshot} <- verify_optional_snapshot(current_bytes, snapshot),
         :ok <- ensure_text(current_bytes),
         {:ok, updated_bytes, replacements} <- apply_edit(current_bytes, mode, max_bytes),
         :ok <- check_size(byte_size(updated_bytes), max_bytes),
         :ok <- check_syntax_gate(canonical, current_bytes, updated_bytes, context.worktree),
         {:ok, recheck_bytes} <- PathGuard.read_bounded(canonical, max_bytes),
         :ok <- Lines.verify_snapshot(recheck_bytes, effective_snapshot),
         {:ok, _written_path} <- Files.write(canonical, updated_bytes) do
      FileCache.invalidate(canonical)
      _ = AB.Index.Store.invalidate_path(context.worktree, canonical)

      base_result = %{
        "path" => PathGuard.display_path(canonical, context.worktree),
        "snapshot" => Lines.snapshot_tag(updated_bytes),
        "bytes_written" => byte_size(updated_bytes),
        "replacements" => replacements,
        "line_ending" => Atom.to_string(Lines.detect_line_ending(updated_bytes))
      }

      {:ok, maybe_attach_diagnostics(base_result, canonical)}
    end
  end

  defp reverify_canonical(path, canonical, context) do
    case PathGuard.verify_existing_file(path, context) do
      {:ok, ^canonical, _stat} -> :ok
      {:ok, _other, _stat} -> {:error, :path_changed}
      {:error, _reason} = error -> error
    end
  end

  defp max_file_bytes(%Context{metadata: meta}) do
    case Map.get(meta, :max_file_bytes) do
      n when is_integer(n) and n > 0 -> min(n, @default_max_file_bytes)
      _other -> @default_max_file_bytes
    end
  end

  defp check_deadline(clock, deadline) do
    if Clock.remaining(clock, deadline) > 0, do: :ok, else: {:error, :timeout}
  end

  @doc """
  Parses and applies an `edit_file` input map to `bytes` while preserving line
  endings and enforcing `max_bytes`.
  """
  @spec apply_input(binary(), map(), pos_integer()) ::
          {:ok, binary(), pos_integer()} | {:error, atom()}
  def apply_input(bytes, input, max_bytes \\ @default_max_file_bytes)
      when is_binary(bytes) and is_map(input) and is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, mode} <- parse_edit_mode(input) do
      apply_edit(bytes, mode, max_bytes)
    end
  end

  # Poka-Yoke priority resolution (#144): accept overlapping disambiguation hints
  # instead of rejecting with :invalid_edit_mode whenever a valid edit intent exists.
  defp parse_edit_mode(input) do
    has_old? = Map.has_key?(input, "old_string")
    has_new? = Map.has_key?(input, "new_string")
    has_start? = Map.has_key?(input, "start_line")
    has_sa? = Map.has_key?(input, "start_anchor")
    has_edits? = Map.has_key?(input, "edits")

    cond do
      has_edits? ->
        case Map.fetch!(input, "edits") do
          edits when is_list(edits) and edits != [] -> {:ok, {:multi, edits}}
          _ -> {:error, :invalid_edit_mode}
        end

      has_sa? and has_new? ->
        start_a = Map.fetch!(input, "start_anchor")
        end_a = Map.get(input, "end_anchor") || start_a
        {:ok, {:anchors, start_a, end_a, Map.fetch!(input, "new_string")}}

      has_old? and has_new? ->
        replace_all? = Map.get(input, "replace_all", false)

        {:ok,
         {:string, Map.fetch!(input, "old_string"), Map.fetch!(input, "new_string"), replace_all?}}

      has_start? and has_new? ->
        start_l = Map.fetch!(input, "start_line")
        end_l = Map.get(input, "end_line") || start_l
        {:ok, {:lines, start_l, end_l, Map.fetch!(input, "new_string")}}

      true ->
        {:error, :invalid_edit_mode}
    end
  end

  defp apply_edit(bytes, {:anchors, start_anchor, end_anchor, new_string}, max_bytes) do
    ending = if Lines.detect_line_ending(bytes) == :crlf, do: "\r\n", else: "\n"
    trailing_nl? = String.ends_with?(bytes, "\n")
    normalized = String.replace(bytes, "\r\n", "\n")
    trimmed = if trailing_nl?, do: String.replace_suffix(normalized, "\n", ""), else: normalized
    lines = if trimmed == "", do: [], else: String.split(trimmed, "\n")

    rep_lines =
      case String.replace(new_string, "\r\n", "\n") do
        "" -> []
        s -> String.split(s, "\n")
      end

    with {:ok, updated_lines} <- Hashline.apply_edit(lines, start_anchor, end_anchor, rep_lines) do
      joined = Enum.join(updated_lines, ending)
      out = if trailing_nl? and joined != "", do: joined <> ending, else: joined

      if byte_size(out) <= max_bytes,
        do: {:ok, out, 1},
        else: {:error, :file_too_large}
    end
  end

  defp apply_edit(bytes, {:string, old_string, new_string, replace_all?}, max_bytes) do
    Lines.replace_string(bytes, old_string, new_string, replace_all?, max_bytes)
  end

  defp apply_edit(bytes, {:lines, start_line, end_line, new_string}, max_bytes) do
    Lines.replace_line_range(bytes, start_line, end_line, new_string, max_bytes)
  end

  defp apply_edit(bytes, {:multi, edits}, max_bytes) do
    Enum.reduce_while(edits, {:ok, bytes, 0}, fn edit, {:ok, acc_bytes, acc_count} ->
      old_string = Map.fetch!(edit, "old_string")
      new_string = Map.fetch!(edit, "new_string")
      replace_all? = Map.get(edit, "replace_all", false)

      case Lines.replace_string(acc_bytes, old_string, new_string, replace_all?, max_bytes) do
        {:ok, next_bytes, count} -> {:cont, {:ok, next_bytes, acc_count + count}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp check_size(size, max_bytes) when size <= max_bytes, do: :ok
  defp check_size(_size, _max_bytes), do: {:error, :file_too_large}

  defp ensure_text(bytes) do
    if Lines.text_file?(bytes), do: :ok, else: {:error, :binary_file}
  end

  defp verify_optional_snapshot(bytes, nil), do: {:ok, Lines.snapshot_tag(bytes)}

  defp verify_optional_snapshot(bytes, snapshot) do
    with :ok <- Lines.verify_snapshot(bytes, snapshot), do: {:ok, snapshot}
  end

  # SWE-agent syntax-gated atomic edit guardrail (#144): reject newly introduced
  # syntax errors in memory before touching disk.
  defp check_syntax_gate(canonical_path, old_bytes, new_bytes, worktree) do
    case Path.extname(canonical_path) do
      ext when ext in [".ex", ".exs"] ->
        case Code.string_to_quoted(new_bytes, file: canonical_path) do
          {:ok, _ast} ->
            :ok

          {:error, {meta, msg, token}} ->
            if match?({:ok, _}, Code.string_to_quoted(old_bytes, file: canonical_path)) do
              line = Keyword.get(meta, :line, 1)

              {:error,
               %{
                 "error" => "syntax_error",
                 "path" => PathGuard.display_path(canonical_path, worktree),
                 "line" => line,
                 "detail" => "#{format_syntax_msg(msg)}#{token}",
                 "hint" =>
                   "Edit was rolled back (file unchanged). Fix the syntax error and retry."
               }}
            else
              :ok
            end
        end

      ".json" ->
        case JSON.decode(new_bytes) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            if match?({:ok, _}, JSON.decode(old_bytes)) do
              {:error,
               %{
                 "error" => "syntax_error",
                 "path" => PathGuard.display_path(canonical_path, worktree),
                 "detail" => inspect(reason),
                 "hint" =>
                   "Edit was rolled back (file unchanged). Fix the JSON syntax error and retry."
               }}
            else
              :ok
            end
        end

      _ ->
        :ok
    end
  end

  defp format_syntax_msg({before_msg, after_msg}), do: "#{before_msg}#{after_msg}"
  defp format_syntax_msg(msg) when is_binary(msg), do: msg
  defp format_syntax_msg(msg), do: inspect(msg)

  defp maybe_attach_diagnostics(result, canonical_path) do
    if Code.ensure_loaded?(AB.LSP.Diagnostics) and
         function_exported?(AB.LSP.Diagnostics, :check_file, 1) do
      case apply(AB.LSP.Diagnostics, :check_file, [canonical_path]) do
        {:ok, [_ | _] = diags} ->
          formatted =
            Enum.map_join(diags, "\n", fn d ->
              "line #{d.line}: #{d.message}"
            end)

          Map.put(result, "diagnostics", formatted)

        _ ->
          result
      end
    else
      result
    end
  rescue
    _ -> result
  end
end
