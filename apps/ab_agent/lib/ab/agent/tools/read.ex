defmodule AB.Agent.Tools.Read do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Files

  @impl true
  def name, do: "read_file"
  @impl true
  def description, do: "Read a UTF-8 file of at most 1500 bytes in the worktree."
  @impl true
  def effect_class, do: :read
  @impl true
  def path_fields, do: ["path"]
  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"path" => %{"type" => "string", "maxLength" => 512, "minLength" => 1}},
      "required" => ["path"],
      "additionalProperties" => false
    }

  @impl true
  def call(%{"path" => path}, context, _deadline) do
    Files.effect(context, fn ->
      with {:ok, path} <- Files.check(context.worktree, path, :regular) do
        Files.read(path, 1500)
      end
    end)
  end
end
