defmodule AB.Agent.Tools.List do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Files
  alias AB.Agent.Tools.Read

  @impl true
  def name, do: "list_files"
  @impl true
  def description, do: "List entries in one worktree directory. Use . for the root."
  @impl true
  def effect_class, do: :read
  @impl true
  def path_fields, do: ["path"]
  @impl true
  def input_schema, do: Read.input_schema()

  @impl true
  def call(%{"path" => path}, context, _deadline) do
    Files.effect(context, fn ->
      with {:ok, path} <- Files.check(context.worktree, path, :directory),
           {:ok, entries} <- File.ls(path) do
        entries = entries |> Enum.filter(&Files.visible?/1) |> Enum.sort()
        text = JSON.encode!(entries)
        if byte_size(text) <= 1500, do: {:ok, text}, else: {:error, :listing_too_large}
      end
    end)
  end
end
