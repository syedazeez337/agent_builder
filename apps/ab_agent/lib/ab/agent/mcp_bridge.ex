defmodule AB.Agent.MCPBridge do
  @moduledoc """
  Supervised manager bridging external `AB.MCP` servers (stdio or Streamable HTTP)
  into `AB.Agent` sessions (#155, RA-21).

  Supports optional external tools such as user-installed `fastsh` over stdio MCP
  on Windows without introducing any native binary or dependency into the repo.
  Enforces per-server allow/deny tool policies, explicit timeouts, output bounds,
  and secret redaction. Never creates atoms from external server or tool names.
  """

  use GenServer

  alias AB.MCP
  alias AB.MCP.Client.{HTTP, Stdio}
  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Tools.{Context, Redact}

  @default_init_timeout_ms 15_000
  @default_call_timeout_ms 120_000
  @max_call_timeout_ms 86_400_000
  @ipc_timeout_grace_ms 2_000
  @max_output_bytes 256 * 1024
  @max_heap_words 8_000_000

  @type server_spec :: %{
          required(:name) => String.t(),
          required(:transport) => :stdio | :http,
          optional(:command) => String.t(),
          optional(:args) => [String.t()],
          optional(:cwd) => String.t(),
          optional(:env) => [{String.t(), String.t()}],
          optional(:env_mode) => :clean | :inherit,
          optional(:url) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:allow_tools) => :all | [String.t()],
          optional(:deny_tools) => [String.t()],
          optional(:timeout_ms) => pos_integer()
        }

  @doc """
  Builds a stdio MCP server spec for the built-in pure-Elixir `elish` MCP
  server (`mix ab.elish.mcp`), usable as an optional MCP shell backend across
  Windows, macOS, and Linux.
  """
  @spec elish_spec(keyword()) :: {:ok, server_spec()} | {:error, term()}
  def elish_spec(opts \\ []) do
    root = opts |> Keyword.get(:root, Keyword.get(opts, :cwd, File.cwd!())) |> Path.expand()
    extra_allows = opts |> Keyword.get(:allow, []) |> Enum.map(&Path.expand/1)
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    with {:ok, %Executable{path: elixir_path}} <- Executable.resolve("elixir") do
      mix_script = Path.join(Path.dirname(elixir_path), "mix")

      allow_args =
        Enum.flat_map(extra_allows, fn path -> ["--allow", path] end)

      args = [mix_script, "ab.elish.mcp", "--root", root] ++ allow_args

      {:ok,
       %{
         name: Keyword.get(opts, :name, "elish"),
         transport: :stdio,
         command: elixir_path,
         args: args,
         cwd: cwd,
         env_mode: Keyword.get(opts, :env_mode, :inherit),
         allow_tools: Keyword.get(opts, :allow_tools, :all),
         deny_tools: Keyword.get(opts, :deny_tools, []),
         timeout_ms: Keyword.get(opts, :timeout_ms, @default_call_timeout_ms)
       }}
    end
  end

  @doc """
  Builds an optional external `fastsh` stdio MCP server spec if `fastsh` is
  installed on PATH (or at `path`). Returns `{:ok, spec}` or `{:error, :enoent}`.
  """
  @spec fastsh_spec(keyword()) :: {:ok, server_spec()} | {:error, term()}
  def fastsh_spec(opts \\ []) do
    command = Keyword.get(opts, :command, "fastsh")
    args = Keyword.get(opts, :args, ["mcp"])

    with {:ok, %Executable{path: resolved}} <- Executable.resolve(command) do
      {:ok,
       %{
         name: Keyword.get(opts, :name, "fastsh"),
         transport: :stdio,
         command: resolved,
         args: args,
         cwd: Keyword.get(opts, :cwd),
         env_mode: Keyword.get(opts, :env_mode, :inherit),
         allow_tools: Keyword.get(opts, :allow_tools, :all),
         deny_tools: Keyword.get(opts, :deny_tools, []),
         timeout_ms: Keyword.get(opts, :timeout_ms, @default_call_timeout_ms)
       }}
    end
  end

  @doc "Starts a supervised MCP bridge for `servers`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)

    gen_opts =
      [spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]] ++
        if(name, do: [name: name], else: [])

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Lists connected MCP servers and their policy-allowed tools."
  @spec list_tools(GenServer.server(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(bridge, timeout \\ 5_000) do
    GenServer.call(bridge, :list_tools, timeout)
  catch
    :exit, _reason -> {:error, :mcp_bridge_unavailable}
  end

  @doc "Calls `tool_name` on external MCP `server_name` with bounded output and redaction."
  @spec call_tool(
          GenServer.server(),
          String.t(),
          String.t(),
          map(),
          Context.t(),
          integer()
        ) :: {:ok, map()} | {:error, term()}
  def call_tool(bridge, server_name, tool_name, arguments, %Context{} = context, deadline)
      when is_binary(server_name) and is_binary(tool_name) and is_map(arguments) do
    remaining = Clock.remaining(context.clock, deadline)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case GenServer.call(
             bridge,
             {:call_tool, server_name, tool_name, arguments, remaining},
             remaining + 2_000
           ) do
        {:ok, result} ->
          {:ok, redact_result(result, context)}

        {:error, _} = err ->
          err
      end
    end
  catch
    :exit, {:timeout, _} -> {:error, {:unknown_effect, :timeout}}
    :exit, reason -> {:error, {:unknown_effect, {:mcp_bridge_exit, reason}}}
  end

  @doc "Stops the bridge and cleanly closes all external MCP server processes."
  @spec stop(GenServer.server()) :: :ok
  def stop(bridge) do
    GenServer.stop(bridge, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.set_label(:ab_agent_mcp_bridge)
    specs = Keyword.get(opts, :servers, [])
    init_timeout = Keyword.get(opts, :init_timeout_ms, @default_init_timeout_ms)

    servers =
      Enum.reduce(specs, %{}, fn spec, acc ->
        case start_server(spec, init_timeout) do
          {:ok, entry} ->
            Map.put(acc, spec.name, entry)

          {:error, reason} ->
            Map.put(acc, spec.name, %{status: :error, reason: reason, spec: spec, tools: []})
        end
      end)

    {:ok, %{servers: servers, init_timeout: init_timeout}}
  end

  @impl GenServer
  def handle_call(:list_tools, _from, state) do
    catalog =
      state.servers
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {name, entry} ->
        %{
          "server" => name,
          "status" => Atom.to_string(entry.status),
          "tools" =>
            Enum.map(entry.tools, fn tool ->
              %{
                "name" => tool["name"],
                "description" => tool["description"] || "",
                "inputSchema" => tool["inputSchema"] || %{"type" => "object"}
              }
            end)
        }
      end)

    {:reply, {:ok, catalog}, state}
  end

  def handle_call({:call_tool, server_name, tool_name, arguments, remaining_ms}, _from, state) do
    case Map.fetch(state.servers, server_name) do
      :error ->
        {:reply, {:error, {:unknown_mcp_server, server_name}}, state}

      {:ok, %{status: :error, reason: reason}} ->
        {:reply, {:error, {:mcp_server_unavailable, reason}}, state}

      {:ok, %{status: :ready, client: client, mod: mod, tools: tools, spec: spec}} ->
        case Enum.find(tools, &(&1["name"] == tool_name)) do
          nil ->
            {:reply, {:error, {:mcp_tool_forbidden_or_unknown, tool_name}}, state}

          _tool ->
            timeout = effective_call_timeout(arguments, spec, remaining_ms)

            result =
              try do
                mod.call_tool(client, tool_name, arguments, timeout: timeout)
              catch
                :exit, reason -> {:error, {:unknown_effect, {:mcp_exit, reason}}}
              end

            {reply, next_state} =
              case result do
                {:ok, map} when is_map(map) ->
                  {{:ok, bound_result(map)}, state}

                {:error, :timeout} ->
                  # Recycle wedged stdio client cleanly so subsequent calls start fresh,
                  # and return a recoverable structured timeout error instead of bricking
                  # the whole session with :tool_outcome_unknown.
                  next = maybe_recycle_stdio_server(state, server_name, spec, client, mod)

                  {{:error,
                    %{
                      "error" => "command_timeout",
                      "timeout_ms" => timeout,
                      "cleanup_confirmed" => spec.transport == :stdio,
                      "output" => ""
                    }}, next}

                {:error, reason} ->
                  {{:error, {:mcp_call_failed, reason}}, state}
              end

            {:reply, reply, next_state}
        end
    end
  end

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, state) do
    servers =
      Map.new(state.servers, fn
        {name, %{client: ^pid} = entry} ->
          {name, %{entry | status: :error, reason: {:exited, reason}, client: nil}}

        other ->
          other
      end)

    {:noreply, %{state | servers: servers}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.servers, fn
      {_name, %{client: pid, mod: mod}} when is_pid(pid) ->
        try do
          if Process.alive?(pid), do: mod.close(pid)
        catch
          :exit, _ -> :ok
        end

      _ ->
        :ok
    end)

    :ok
  end

  defp start_server(%{transport: :stdio} = spec, init_timeout) do
    opts =
      [
        command: Map.fetch!(spec, :command),
        args: Map.get(spec, :args, []),
        env: Map.get(spec, :env, []),
        env_mode: Map.get(spec, :env_mode, :clean)
      ] ++ if(is_binary(spec[:cwd]), do: [cwd: spec[:cwd]], else: [])

    with {:ok, client} <- MCP.start_stdio_client(opts),
         {:ok, _init} <- Stdio.initialize(client, timeout: init_timeout),
         {:ok, raw_tools} <- Stdio.list_tools(client, timeout: init_timeout) do
      tools = filter_and_validate_tools(raw_tools, spec)
      {:ok, %{status: :ready, client: client, mod: Stdio, spec: spec, tools: tools}}
    end
  end

  defp start_server(%{transport: :http} = spec, init_timeout) do
    opts = [
      url: Map.fetch!(spec, :url),
      headers: Map.get(spec, :headers, [])
    ]

    with {:ok, client} <- MCP.start_http_client(opts),
         {:ok, _init} <- HTTP.initialize(client, timeout: init_timeout),
         {:ok, raw_tools} <- HTTP.list_tools(client, timeout: init_timeout) do
      tools = filter_and_validate_tools(raw_tools, spec)
      {:ok, %{status: :ready, client: client, mod: HTTP, spec: spec, tools: tools}}
    end
  end

  defp start_server(spec, _init_timeout), do: {:error, {:invalid_transport, spec}}

  defp filter_and_validate_tools(raw_tools, spec) do
    allow = Map.get(spec, :allow_tools, :all)
    deny = MapSet.new(Map.get(spec, :deny_tools, []))

    Enum.filter(raw_tools, fn tool ->
      name = tool["name"]
      schema = tool["inputSchema"]

      is_binary(name) and
        not MapSet.member?(deny, name) and
        (allow == :all or (is_list(allow) and name in allow)) and
        (is_nil(schema) or is_map(schema))
    end)
  end

  defp bound_result(map) do
    encoded = JSON.encode!(map)

    if byte_size(encoded) <= @max_output_bytes do
      map
    else
      %{"truncated" => true, "text" => binary_part(encoded, 0, @max_output_bytes)}
    end
  end

  defp redact_result(map, context) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, Redact.redact_string(v, context)}
      {k, v} when is_list(v) -> {k, Enum.map(v, &redact_value(&1, context))}
      {k, v} when is_map(v) -> {k, redact_result(v, context)}
      other -> other
    end)
  end

  defp effective_call_timeout(arguments, spec, remaining_ms) do
    requested =
      case arguments do
        %{"timeout_ms" => ms} when is_integer(ms) and ms > 0 ->
          # Give the MCP server's own internal command timeout a small grace window
          # so it can reap the process and return partial output before JSON-RPC times out.
          ms + @ipc_timeout_grace_ms

        %{"timeout_s" => s} when is_integer(s) and s > 0 ->
          s * 1_000 + @ipc_timeout_grace_ms

        _ ->
          Map.get(spec, :timeout_ms, @default_call_timeout_ms)
      end

    max_allowed = Map.get(spec, :max_timeout_ms, @max_call_timeout_ms)
    requested |> min(max_allowed) |> min(remaining_ms) |> max(1)
  end

  defp maybe_recycle_stdio_server(state, server_name, %{transport: :stdio} = spec, client, mod) do
    try do
      if is_pid(client) and Process.alive?(client), do: mod.close(client)
    catch
      :exit, _ -> :ok
    end

    next_entry =
      case start_server(spec, state.init_timeout) do
        {:ok, entry} ->
          entry

        {:error, reason} ->
          %{status: :error, reason: reason, spec: spec, tools: []}
      end

    %{state | servers: Map.put(state.servers, server_name, next_entry)}
  end

  defp maybe_recycle_stdio_server(state, _server_name, _spec, _client, _mod), do: state

  defp redact_value(v, context) when is_binary(v), do: Redact.redact_string(v, context)
  defp redact_value(v, context) when is_map(v), do: redact_result(v, context)
  defp redact_value(v, _context), do: v
end
