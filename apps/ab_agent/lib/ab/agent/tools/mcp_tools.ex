defmodule AB.Agent.Tools.MCPList do
  @moduledoc """
  Native `mcp_list` tool exposing connected external MCP servers and their
  policy-allowed tool schemas to `AB.Agent` (#155, RA-21).
  """

  @behaviour AB.Tools.Tool

  alias AB.Agent.MCPBridge
  alias AB.Tools.{Context, Tool}

  @doc "Returns the registered tool name (`\"mcp_list\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "mcp_list"

  @doc "Returns the model-facing description of `mcp_list`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "List connected external MCP servers and their available tools and input schemas."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `mcp_list`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{}
    }
  end

  @doc "Returns `:read` effect class."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Returns `[]` (no filesystem paths)."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: []

  @doc "External server metadata is untrusted."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Lists tools from the `mcp_bridge` stored in `context.metadata`."
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(_input, %Context{metadata: meta}, _deadline) do
    case Map.get(meta, :mcp_bridge) do
      nil ->
        {:ok, %{"servers" => []}}

      bridge ->
        with {:ok, servers} <- MCPBridge.list_tools(bridge), do: {:ok, %{"servers" => servers}}
    end
  end
end

defmodule AB.Agent.Tools.MCPCall do
  @moduledoc """
  Native `mcp_call` tool for invoking policy-allowed tools on external MCP
  servers (such as optional user-installed `fastsh` on Windows) (#155, RA-21).
  """

  @behaviour AB.Tools.Tool

  alias AB.Agent.MCPBridge
  alias AB.Tools.{Context, Tool}

  @doc "Returns the registered tool name (`\"mcp_call\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "mcp_call"

  @doc "Returns the model-facing description of `mcp_call`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Invoke a tool exposed by a connected external MCP server (discover tools first with mcp_list)."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `mcp_call`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["server", "tool"],
      "additionalProperties" => false,
      "properties" => %{
        "server" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "tool" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "arguments" => %{"type" => "object"}
      }
    }
  end

  @doc "Returns `:shell` effect class (external side effects possible)."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :shell

  @doc "Returns `[]`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: []

  @doc "External MCP tool outputs are untrusted."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc "Invokes `tool` on `server` via the `mcp_bridge` in `context.metadata`."
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{metadata: meta} = context, deadline) do
    case Map.get(meta, :mcp_bridge) do
      nil ->
        {:error, :mcp_bridge_not_configured}

      bridge ->
        server = Map.fetch!(input, "server")
        tool = Map.fetch!(input, "tool")
        arguments = Map.get(input, "arguments", %{})
        MCPBridge.call_tool(bridge, server, tool, arguments, context, deadline)
    end
  end
end
