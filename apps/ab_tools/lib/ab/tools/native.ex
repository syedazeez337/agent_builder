defmodule AB.Tools.Native do
  @moduledoc """
  Built-in native tool implementations for `ab_tools`.

  Provides `read_file`, `search`, `edit_file`, `create_file`, and `shell`, all
  implementing `AB.Tools.Tool` with JSON Schema Draft 2020-12 input schemas,
  effect classes, and path scope security checks.
  """

  alias AB.Tools.Native.{CreateFile, Diff, EditFile, Inspect, Outline, ReadFile, Search, Shell}
  alias AB.Tools.Registry

  @modules [ReadFile, Search, EditFile, CreateFile, Shell, Outline, Diff, Inspect]

  @doc "Returns the list of all built-in native tool modules."
  @spec modules() :: [module()]
  def modules, do: @modules

  @doc """
  Registers all built-in native tools in `registry`.

  Returns `:ok` if every tool registers cleanly, or `{:error, {module, reason}}`
  on the first failure.
  """
  @spec register_all(Registry.server()) :: :ok | {:error, {module(), Registry.register_error()}}
  def register_all(registry \\ Registry) do
    Enum.reduce_while(@modules, :ok, fn module, :ok ->
      case Registry.register(registry, module) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {module, reason}}}
      end
    end)
  end
end
