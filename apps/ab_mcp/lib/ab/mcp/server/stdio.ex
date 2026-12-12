defmodule AB.MCP.Server.Stdio do
  @moduledoc """
  Newline-delimited JSON-RPC 2.0 MCP server over standard input and output.

  Writes strictly one compact JSON-RPC object per line to stdout with no log
  chatter, making it directly usable as a stdio MCP server for Claude Code,
  Codex, and other MCP hosts.
  """

  alias AB.MCP.Protocol
  alias AB.MCP.Server.Handler

  @doc """
  Runs the stdio MCP server loop until EOF.

  Options:
    * `:handler` - prebuilt `AB.MCP.Server.Handler.t()` (or `:tools` / `:resources` / `:prompts`)
    * `:read_line` - zero-arity function returning binary line or `:eof` (defaults to `IO.read(:stdio, :line)`)
    * `:write_line` - one-arity function writing a line ending in `"\\n"` (defaults to `IO.binwrite(:stdio, line)`)
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) when is_list(opts) do
    handler =
      case Keyword.fetch(opts, :handler) do
        {:ok, %Handler{} = h} -> h
        :error -> Handler.new!(opts)
      end

    read_line = Keyword.get(opts, :read_line, fn -> IO.binread(:stdio, :line) end)
    write_line = Keyword.get(opts, :write_line, fn line -> IO.binwrite(:stdio, line) end)

    loop(handler, read_line, write_line)
  end

  defp loop(handler, read_line, write_line) do
    case read_line.() do
      :eof ->
        :ok

      {:error, _reason} ->
        :ok

      line when is_binary(line) ->
        trimmed = String.trim(line)

        if trimmed == "" do
          loop(handler, read_line, write_line)
        else
          {response, next_handler} = dispatch_line(handler, trimmed)

          if is_map(response) do
            {:ok, encoded} = Protocol.encode_line(response)
            write_line.(encoded)
          end

          loop(next_handler, read_line, write_line)
        end
    end
  end

  defp dispatch_line(handler, line) do
    case Protocol.decode(line) do
      {:ok, msg} ->
        Handler.handle_message(handler, msg)

      {:error, {:parse_error, _}} ->
        {Protocol.error(nil, Protocol.parse_error_code(), "Parse error"), handler}

      {:error, :invalid_request} ->
        {Protocol.error(nil, Protocol.invalid_request_code(), "Invalid Request"), handler}
    end
  end
end
