defmodule AB.Agent.Tools.Write do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Files
  alias AB.Tools.Native.Lines

  @max_file_bytes 2 * 1024 * 1024

  @impl true
  def name, do: "write_file"
  @impl true
  def description,
    do:
      "Write UTF-8 text (up to 2 MiB) to a file in the worktree, creating parent directories and preserving existing line endings."

  @impl true
  def effect_class, do: :write
  @impl true
  def path_fields, do: ["path"]
  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "maxLength" => 512, "minLength" => 1},
        "content" => %{"type" => "string", "maxLength" => @max_file_bytes}
      },
      "required" => ["path", "content"],
      "additionalProperties" => false
    }
  end

  @impl true
  def call(%{"path" => path, "content" => bytes}, context, _deadline)
      when is_binary(bytes) and byte_size(bytes) <= @max_file_bytes do
    Files.effect(context, fn ->
      with {:ok, canonical} <- resolve_target(context.worktree, path),
           :ok <- File.mkdir_p(Path.dirname(canonical)),
           normalized = preserve_existing_line_endings(canonical, bytes),
           {:ok, _} <- AB.Platform.Files.write(canonical, normalized) do
        AB.Tools.FileCache.invalidate(canonical)
        _ = AB.Index.Store.invalidate_path(context.worktree, canonical)
        {:ok, "File written (#{byte_size(normalized)} bytes)."}
      end
    end)
  end

  def call(_, _, _), do: {:error, :file_too_large}

  defp resolve_target(worktree, path) do
    with {:ok, root} <- AB.Platform.Path.normalize(worktree),
         {:ok, candidate} <-
           if(Path.type(path) == :absolute,
             do: AB.Platform.Path.normalize(path),
             else: AB.Platform.Path.resolve_within(root, path)
           ),
         {:ok, true} <- AB.Platform.Path.within?(root, candidate),
         rest = Enum.drop(Path.split(candidate), length(Path.split(root))),
         true <- rest != [] and Enum.all?(rest, &Files.visible?/1),
         :ok <- ensure_safe_ancestors(root, Enum.drop(rest, -1)) do
      Files.check(root, candidate, :write)
    else
      {:ok, false} -> {:error, :unsafe_path}
      false -> {:error, :unsafe_path}
      {:error, _} = err -> err
    end
  end

  defp ensure_safe_ancestors(_dir, []), do: :ok

  defp ensure_safe_ancestors(dir, [part | rest]) do
    next = Path.join(dir, part)

    case File.lstat(next) do
      {:ok, %{type: :directory}} ->
        ensure_safe_ancestors(next, rest)

      {:ok, _other} ->
        {:error, :unsafe_path}

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(next) do
          ensure_safe_ancestors(next, rest)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp preserve_existing_line_endings(canonical, content) do
    case File.read(canonical) do
      {:ok, existing} ->
        eol = Lines.detect_line_ending(existing)
        lf = String.replace(content, "\r\n", "\n")
        if eol == :crlf, do: String.replace(lf, "\n", "\r\n"), else: lf

      {:error, _} ->
        content
    end
  end
end
