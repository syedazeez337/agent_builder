defmodule AB.Agent.Tools.Write do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Files

  @impl true
  def name, do: "write_file"
  @impl true
  def description, do: "Write up to 1500 UTF-8 bytes to a file in an existing worktree directory."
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
        "content" => %{"type" => "string", "maxLength" => 1500}
      },
      "required" => ["path", "content"],
      "additionalProperties" => false
    }
  end

  @impl true
  def call(%{"path" => path, "content" => bytes}, context, _deadline)
      when byte_size(bytes) <= 1500 do
    Files.effect(context, fn ->
      with {:ok, path} <- Files.check(context.worktree, path, :write) do
        case AB.Platform.Files.write(path, bytes) do
          {:ok, _} -> {:ok, "File written."}
          {:error, _} -> {:error, {:unknown_effect, :publication_failed}}
        end
      end
    end)
  end

  def call(_, _, _), do: {:error, :file_too_large}
end
