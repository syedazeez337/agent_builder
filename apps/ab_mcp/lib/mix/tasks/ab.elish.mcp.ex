defmodule Mix.Tasks.Ab.Elish.Mcp do
  @shortdoc "Runs the pure-Elixir elish MCP server over stdio"
  @moduledoc """
  Starts a standalone stdio MCP server exposing the 3 `elish` tools (`run`,
  `run_batch`, `session`) over newline-delimited JSON-RPC 2.0.

  ## Usage

      mix ab.elish.mcp [--root PATH] [--allow PATH] [--help]

  ## Flags

    * `--root PATH`   Default working directory and authorized path root
                      (defaults to the current directory).
    * `--allow PATH`  Additional authorized root directory (may be repeated).
    * `--help`, `-h`  Print this usage guide and exit 0.
  """

  use Mix.Task

  alias AB.MCP.Elish
  alias AB.MCP.Protocol
  alias AB.MCP.Server.Stdio

  @impl Mix.Task
  def run(args) do
    if "--help" in args or "-h" in args do
      Mix.shell().info(@moduledoc)
    else
      {opts, _rest, _invalid} =
        OptionParser.parse(args, strict: [root: :string, allow: :keep])

      # Silence Logger on stdout so MCP hosts receive pure JSON-RPC frames.
      Logger.configure(level: :none)
      Application.put_env(:logger, :level, :none)
      Mix.Task.run("app.start", [])

      root = opts |> Keyword.get(:root, File.cwd!()) |> Path.expand()
      extra_allows = opts |> Keyword.get_values(:allow) |> Enum.map(&Path.expand/1)
      allowed_roots = Enum.uniq([root | extra_allows])

      Stdio.run(
        server_info: %{"name" => "elish", "version" => "0.1.0"},
        instructions:
          "Pure-Elixir fast cached shell MCP (`elish`, protocol #{Protocol.protocol_version()}). Tools: `run`, `run_batch`, `session`.",
        tools: Elish.tools(root: root, allowed_roots: allowed_roots)
      )
    end
  end
end
