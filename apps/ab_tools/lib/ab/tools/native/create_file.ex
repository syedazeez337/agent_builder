defmodule AB.Tools.Native.CreateFile do
  @moduledoc """
  Native `create_file` tool for creating a new file inside the worktree.

  Refuses to overwrite any existing file, directory, or symlink (`:eexist`,
  `:eisdir`, or `:symlink_escape`). Publishes strictly through
  `AB.Platform.Files.write_new/2` (staged temp file, flush, exclusive link) so
  a failed write never exposes an empty or partial destination file.
  """

  @behaviour AB.Tools.Tool

  alias AB.Observe.Clock
  alias AB.Platform.Files
  alias AB.Tools.{Context, FileCache, Tool}
  alias AB.Tools.Native.{Lines, PathGuard}

  @max_file_bytes 2 * 1024 * 1024

  @doc "Returns the registered tool name (`\"create_file\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "create_file"

  @doc "Returns the model-facing description of `create_file`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Create a new file inside the worktree (automatically creates parent directories). Refuses if the target path already exists."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `create_file`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["path", "content"],
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{"type" => "string", "minLength" => 1},
        "content" => %{"type" => "string"},
        "create_parents" => %{"type" => "boolean"}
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

  @doc "Returns `false` because `create_file` returns structured write metadata only."
  @spec untrusted_output?() :: boolean()
  @impl AB.Tools.Tool
  def untrusted_output?, do: false

  @doc """
  Creates a new file at the verified path using `AB.Platform.Files.write_new/2`.
  """
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    path = Map.fetch!(input, "path")
    content = Map.fetch!(input, "content")
    create_parents? = Map.get(input, "create_parents", true)

    with :ok <- check_deadline(context.clock, deadline),
         :ok <- check_size(byte_size(content)),
         {:ok, canonical} <- PathGuard.verify_new(path, context),
         :ok <- ensure_parent_dir(canonical, create_parents?),
         {:ok, _written_path} <- Files.write_new(canonical, content) do
      FileCache.invalidate(canonical)
      _ = AB.Index.Store.invalidate_path(context.worktree, canonical)

      {:ok,
       %{
         "path" => PathGuard.display_path(canonical, context.worktree),
         "snapshot" => Lines.snapshot_tag(content),
         "bytes_written" => byte_size(content)
       }}
    end
  end

  defp check_deadline(clock, deadline) do
    if Clock.remaining(clock, deadline) > 0, do: :ok, else: {:error, :timeout}
  end

  defp check_size(size) when size <= @max_file_bytes, do: :ok
  defp check_size(_size), do: {:error, :content_too_large}

  defp ensure_parent_dir(canonical, create_parents?) do
    parent = Path.dirname(canonical)

    cond do
      File.dir?(parent) -> :ok
      create_parents? -> File.mkdir_p(parent)
      true -> {:error, :enoent}
    end
  end
end
