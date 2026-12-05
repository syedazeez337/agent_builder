defmodule AB.MCP do
  @moduledoc """
  Public facade for Model Context Protocol (MCP) clients and servers (Rung 17).

  Pinned protocol revision: `2026-07-28`.

  ## Clients

    * `start_stdio_client/1` - launches an external MCP server subprocess over
      stdio via `AB.Process` (cross-platform supervised process-group cleanup).
    * `start_http_client/1` - connects to a Streamable HTTP MCP server via
      `AB.HTTPC` (supporting both JSON and SSE responses plus `MCP-Session-Id`).

  ## Servers

    * `start_http_server/1` - mounts a Streamable HTTP MCP server behind
      `AB.HTTP.start_server/1` (loopback bind, Host-header DNS-rebinding guard,
      and per-session access token or OAuth 2.1 `:verify` callback).
    * `run_stdio_server/1` - runs a newline-delimited JSON-RPC 2.0 MCP server
      over standard input and output.
  """

  alias AB.MCP.Client.{HTTP, Stdio}
  alias AB.MCP.Protocol
  alias AB.MCP.Server.HTTP, as: HTTPServer
  alias AB.MCP.Server.Stdio, as: StdioServer

  @doc "Returns the pinned MCP protocol revision (`\"2026-07-28\"`)."
  @spec protocol_version() :: String.t()
  defdelegate protocol_version, to: Protocol

  @doc "Starts an MCP client over stdio backed by `AB.Process`."
  @spec start_stdio_client(keyword()) :: GenServer.on_start()
  def start_stdio_client(opts), do: Stdio.start_link(opts)

  @doc "Starts an MCP client over Streamable HTTP backed by `AB.HTTPC`."
  @spec start_http_client(keyword()) :: GenServer.on_start()
  def start_http_client(opts), do: HTTP.start_link(opts)

  @doc "Starts a loopback Streamable HTTP MCP server backed by `AB.HTTP`."
  @spec start_http_server(keyword()) :: DynamicSupervisor.on_start_child() | {:error, term()}
  def start_http_server(opts), do: HTTPServer.start_server(opts)

  @doc "Stops a running Streamable HTTP MCP server."
  @spec stop_http_server(pid() | term()) :: :ok | {:error, :not_found}
  def stop_http_server(server), do: HTTPServer.stop_server(server)

  @doc "Runs a blocking MCP stdio server loop."
  @spec run_stdio_server(keyword()) :: :ok
  def run_stdio_server(opts \\ []), do: StdioServer.run(opts)
end
