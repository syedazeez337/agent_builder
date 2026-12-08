defmodule Mix.Tasks.Ab.Mcp.Stdio do
  @shortdoc "Runs the Agent Builder MCP server over stdio"
  @moduledoc """
  Starts a stdio MCP server exposing Agent Builder tools over newline-delimited
  JSON-RPC 2.0 (pinned protocol revision `2026-07-28`).

  ## Usage

      mix ab.mcp.stdio [--repo PATH] [--help]

  ## Flags

    * `--repo PATH`   Index `PATH` with `AB.Index` and expose Explorer MCP tools
                      (`explorer_search`, `explorer_component`, `explorer_callees`,
                      `explorer_callers`, `explorer_impact`, `explorer_files`,
                      `explorer_examples`) alongside built-in tools.
    * `--help`, `-h`  Print this usage guide and exit 0.

  Logger output is disabled before serving so stdout carries only clean
  JSON-RPC 2.0 frames.
  """

  use Mix.Task

  alias AB.Index
  alias AB.Index.MCP, as: ExplorerMCP
  alias AB.MCP.Protocol
  alias AB.MCP.Server.Stdio

  @impl Mix.Task
  def run(args) do
    if "--help" in args or "-h" in args do
      Mix.shell().info(@moduledoc)
    else
      {opts, _rest, _invalid} = OptionParser.parse(args, strict: [repo: :string])
      # Silence Logger on stdout so MCP hosts receive pure JSON-RPC frames.
      Logger.configure(level: :none)
      Application.put_env(:logger, :level, :none)
      Mix.Task.run("app.start", [])

      explorer_tools =
        case Keyword.get(opts, :repo) do
          path when is_binary(path) and path != "" ->
            case Index.build(path) do
              {:ok, idx} -> ExplorerMCP.tools(idx)
              {:error, _} -> []
            end

          _ ->
            []
        end

      Stdio.run(
        server_info: %{"name" => "agent_builder", "version" => "0.1.0"},
        instructions:
          "Agent Builder native MCP server (pinned revision #{Protocol.protocol_version()}).",
        tools: default_tools() ++ explorer_tools
      )
    end
  end

  @doc false
  def default_tools do
    read_only_annotations = %{
      "readOnlyHint" => true,
      "destructiveHint" => false,
      "idempotentHint" => true,
      "openWorldHint" => false
    }

    [
      %{
        name: "ab_server_info",
        description: "Returns Agent Builder MCP server identity and pinned protocol revision.",
        annotations: read_only_annotations,
        input_schema: %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        },
        handler: fn _args ->
          {:ok,
           %{
             "server" => "agent_builder",
             "protocol_version" => Protocol.protocol_version(),
             "supported_versions" => Protocol.supported_versions()
           }}
        end
      },
      %{
        name: "ab_echo",
        description: "Echoes a message back after applying Agent Builder secret redaction.",
        annotations: read_only_annotations,
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "message" => %{"type" => "string", "minLength" => 1}
          },
          "required" => ["message"],
          "additionalProperties" => false
        },
        handler: fn %{"message" => message} ->
          {:ok, "echo: #{message}"}
        end
      },
      %{
        name: "ab_add_numbers",
        description: "Adds two numbers and returns their exact sum.",
        annotations: read_only_annotations,
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "a" => %{"type" => "number"},
            "b" => %{"type" => "number"}
          },
          "required" => ["a", "b"],
          "additionalProperties" => false
        },
        handler: fn %{"a" => a, "b" => b} ->
          {:ok, %{"sum" => a + b}}
        end
      }
    ]
  end
end
