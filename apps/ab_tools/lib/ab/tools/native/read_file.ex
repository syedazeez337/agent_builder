defmodule AB.Tools.Native.ReadFile do
  @moduledoc """
  Native `read_file` tool for tagged reads inside the authorized worktree.

  Reads a UTF-8 text file using a bounded chunked read (at most `max_file_bytes`
  plus one byte before returning `{:error, :file_too_large}`), computes a
  `"sha256:<hex>"` snapshot tag of the raw bytes, redacts the whole file text
  before slicing any optional 1-based inclusive line range (so multiline secrets
  such as PEM private keys are redacted even on partial-range reads), and
  returns the result inside `AB.Tools.Untrusted`.
  """

  @behaviour AB.Tools.Tool

  alias AB.Observe.Clock
  alias AB.Tools.{Context, Tool}
  alias AB.Tools.Native.{Lines, PathGuard}

  @default_max_file_bytes 2 * 1024 * 1024

  @doc "Returns the registered tool name (`\"read_file\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "read_file"

  @doc "Returns the model-facing description of `read_file`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Read a UTF-8 text file inside the worktree with an optional 1-based inclusive line range. " <>
      "Returns the content and a snapshot tag required by edit_file."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `read_file`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["path"],
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{"type" => "string", "minLength" => 1},
        "start_line" => %{"type" => "integer", "minimum" => 1},
        "end_line" => %{"type" => "integer", "minimum" => 1}
      }
    }
  end

  @doc "Returns the effect class (`:read`)."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Returns the path fields enforced by `AB.Tools.Policy` (`[\"path\"]`)."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @doc "Returns `true` so `AB.Tools.dispatch/4` wraps output in `AB.Tools.Untrusted`."
  @spec untrusted_output?() :: boolean()
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc """
  Reads the verified file, redacts secrets on the full content before slicing,
  and returns the content and raw-byte snapshot tag.
  """
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    path = Map.fetch!(input, "path")
    start_line = Map.get(input, "start_line")
    end_line = Map.get(input, "end_line")
    max_bytes = max_file_bytes(context)

    with :ok <- check_deadline(context.clock, deadline),
         :ok <- validate_range_order(start_line, end_line),
         {:ok, canonical, stat} <- PathGuard.verify_existing_file(path, context),
         :ok <- check_size(stat.size, max_bytes),
         {:ok, bytes} <- AB.Tools.FileCache.read_bounded(canonical, max_bytes),
         :ok <- ensure_text(bytes),
         redacted = Lines.redact_preserving_lines(bytes, context),
         {:ok, slice} <- Lines.slice(redacted, start_line, end_line) do
      {:ok,
       %{
         "path" => PathGuard.display_path(canonical, context.worktree),
         "snapshot" => Lines.snapshot_tag(bytes),
         "content" => slice.content,
         "start_line" => slice.start_line,
         "end_line" => slice.end_line,
         "total_lines" => slice.total_lines,
         "line_ending" => Atom.to_string(Lines.detect_line_ending(bytes))
       }}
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

  defp validate_range_order(start_line, end_line)
       when is_integer(start_line) and is_integer(end_line) and end_line < start_line do
    {:error, :invalid_line_range}
  end

  defp validate_range_order(_start_line, _end_line), do: :ok

  defp check_size(size, max_bytes) when size <= max_bytes, do: :ok
  defp check_size(_size, _max_bytes), do: {:error, :file_too_large}

  defp ensure_text(bytes) do
    if Lines.text_file?(bytes), do: :ok, else: {:error, :binary_file}
  end
end
