defmodule AB.Tools.RegistryTest do
  use ExUnit.Case, async: true

  alias AB.Tools.Policy
  alias AB.Tools.Registry
  alias AB.Tools.Testing.ScriptedTool

  defmodule ReadTool do
    use ScriptedTool,
      name: "file.read",
      description: "Read a file",
      effect_class: :read,
      path_fields: ["path"]
  end

  defmodule WriteTool do
    use ScriptedTool,
      name: "file.write",
      description: "Write a file",
      effect_class: :write,
      path_fields: ["path"]
  end

  defmodule DuplicateReadTool do
    use ScriptedTool,
      name: "file.read",
      description: "Duplicate read tool",
      effect_class: :read
  end

  defmodule InvalidSchemaTool do
    @behaviour AB.Tools.Tool

    @impl AB.Tools.Tool
    def name, do: "broken.schema"

    @impl AB.Tools.Tool
    def description, do: "Tool with invalid JSON schema"

    @impl AB.Tools.Tool
    def input_schema, do: %{"type" => "not_a_real_type"}

    @impl AB.Tools.Tool
    def effect_class, do: :read

    @impl AB.Tools.Tool
    def call(_input, _context, _deadline), do: {:ok, "never"}
  end

  defmodule InvalidNameTool do
    @behaviour AB.Tools.Tool

    @impl AB.Tools.Tool
    def name, do: "INVALID NAME!"

    @impl AB.Tools.Tool
    def description, do: "Tool with invalid name"

    @impl AB.Tools.Tool
    def input_schema, do: %{"type" => "object"}

    @impl AB.Tools.Tool
    def effect_class, do: :read

    @impl AB.Tools.Tool
    def call(_input, _context, _deadline), do: {:ok, "never"}
  end

  defmodule InvalidEffectTool do
    @behaviour AB.Tools.Tool

    @impl AB.Tools.Tool
    def name, do: "bad.effect"

    @impl AB.Tools.Tool
    def description, do: "Tool with bad effect class"

    @impl AB.Tools.Tool
    def input_schema, do: %{"type" => "object"}

    @impl AB.Tools.Tool
    def effect_class, do: :teleport

    @impl AB.Tools.Tool
    def call(_input, _context, _deadline), do: {:ok, "never"}
  end

  test "registers, fetches, lists, and unregisters tools" do
    reg = start_supervised!({Registry, max_tools: 10})

    assert :ok = Registry.register(reg, WriteTool)
    assert :ok = Registry.register(reg, ReadTool)
    assert Registry.count(reg) == 2

    assert {:ok, entry} = Registry.fetch(reg, "file.read")
    assert entry.module == ReadTool
    assert entry.effect_class == :read
    assert entry.path_fields == ["path"]

    assert Enum.map(Registry.list(reg), & &1.name) == ["file.read", "file.write"]
    assert {:error, :not_found} = Registry.fetch(reg, "missing")

    assert :ok = Registry.unregister(reg, "file.read")
    assert Registry.count(reg) == 1
    assert {:error, :not_found} = Registry.unregister(reg, "file.read")
  end

  test "rejects duplicate tool names" do
    reg = start_supervised!({Registry, max_tools: 10})

    assert :ok = Registry.register(reg, ReadTool)
    assert {:error, :duplicate_tool} = Registry.register(reg, DuplicateReadTool)
    assert Registry.count(reg) == 1
  end

  test "enforces bounded registry size" do
    reg = start_supervised!({Registry, max_tools: 1})

    assert :ok = Registry.register(reg, ReadTool)
    assert {:error, :registry_full} = Registry.register(reg, WriteTool)
    assert Registry.count(reg) == 1
  end

  test "rejects invalid schemas, names, and effect classes at registration" do
    reg = start_supervised!({Registry, max_tools: 10})

    assert {:error, {:invalid_schema, _reason}} = Registry.register(reg, InvalidSchemaTool)
    assert {:error, {:invalid_schema, _reason}} = Registry.register(reg, InvalidNameTool)

    assert {:error, {:invalid_tool, {:invalid_effect_class, :teleport}}} =
             Registry.register(reg, InvalidEffectTool)

    assert {:error, {:invalid_tool, :expected_module}} = Registry.register(reg, "not_a_module")
    assert Registry.count(reg) == 0
  end

  test "lists tools for a model filtered by actor policy" do
    reg = start_supervised!({Registry, max_tools: 10})

    assert :ok = Registry.register(reg, ReadTool)
    assert :ok = Registry.register(reg, WriteTool)

    all_specs = Registry.list_for_model(reg)
    assert Enum.map(all_specs, & &1["name"]) == ["file.read", "file.write"]
    assert hd(all_specs)["input_schema"]["type"] == "object"

    {:ok, reviewer_role} = Policy.role(:reviewer)
    {:ok, reviewer} = Policy.new_actor("reviewer-1", reviewer_role)

    filtered = Registry.list_for_model(reg, reviewer)
    assert Enum.map(filtered, & &1["name"]) == ["file.read"]
  end

  test "handles ETS table disappearance cleanly on named registry reads" do
    name = :"ab_tools_ephemeral_reg_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Registry, name: name, max_tools: 4}, id: name)

    assert :ok = Registry.register(name, ReadTool)
    assert Registry.count(name) == 1

    :ok = stop_supervised!(name)
    refute Process.alive?(pid)

    assert {:error, :unavailable} = Registry.fetch(name, "file.read")
    assert Registry.list(name) == []
    assert Registry.count(name) == 0
  end
end
