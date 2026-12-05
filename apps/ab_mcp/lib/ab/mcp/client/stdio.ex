defmodule AB.MCP.Client.Stdio do
  @moduledoc """
  MCP client over stdio backed by `AB.Platform.Executable` and `AB.Process`
  (Rung 17, pinned protocol revision `2026-07-28`).

  Owns the child `AB.Process` job inside a single GenServer so process-group
  cleanup runs automatically on `close/1` or owner exit across Windows, macOS,
  and Linux. Because `AB.Process` merges stdout and stderr into one line stream,
  non-JSON diagnostic lines emitted by third-party servers are safely ignored
  while JSON-RPC 2.0 responses are matched by request ID.
  """

  use GenServer

  alias AB.MCP.Protocol
  alias AB.Platform.Executable
  alias AB.Process, as: ABProcess

  @default_request_timeout 15_000
  @default_process_timeout 3_600_000
  @stdin_ready_retry_ms 15

  @type client :: GenServer.server()

  @doc """
  Starts an MCP stdio client by launching `command` with `args`.

  Options:
    * `:command` (required) - executable name or path resolved via `AB.Platform.Executable`
    * `:args` - list of string arguments (default `[]`)
    * `:env` - list of `{key, value}` environment overrides (default `[]`)
    * `:cwd` - optional absolute working directory
    * `:env_mode` - `:inherit` (default) or `:clean`
    * `:process_timeout` - overall child lifetime bound in ms (default `3_600_000`)
    * `:max_output_bytes` - max cumulative stream bytes (default `64 * 1024 * 1024`)
    * `:max_line_bytes` - max single line bytes (default `1024 * 1024`)
    * `:client_info` - `%{"name" => ..., "version" => ...}`
    * `:protocol_version` - requested MCP version (default `"2026-07-28"`)
    * `:name` - optional GenServer name
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @doc "Performs the MCP `initialize` handshake and sends `notifications/initialized`."
  @spec initialize(client(), keyword()) :: {:ok, map()} | {:error, term()}
  def initialize(client, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_request_timeout)
    GenServer.call(client, {:initialize, timeout}, timeout + 2_000)
  end

  @doc "Sends an MCP `ping` request."
  @spec ping(client(), keyword()) :: {:ok, map()} | {:error, term()}
  def ping(client, opts \\ []) do
    request(client, "ping", %{}, opts)
  end

  @doc "Lists tools exposed by the remote MCP server (`tools/list`)."
  @spec list_tools(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(client, opts \\ []) do
    case request(client, "tools/list", %{}, opts) do
      {:ok, %{"tools" => tools}} when is_list(tools) -> {:ok, tools}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Invokes a tool on the remote MCP server (`tools/call`)."
  @spec call_tool(client(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def call_tool(client, name, arguments \\ %{}, opts \\ [])
      when is_binary(name) and is_map(arguments) do
    request(client, "tools/call", %{"name" => name, "arguments" => arguments}, opts)
  end

  @doc "Lists resources exposed by the remote MCP server (`resources/list`)."
  @spec list_resources(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_resources(client, opts \\ []) do
    case request(client, "resources/list", %{}, opts) do
      {:ok, %{"resources" => resources}} when is_list(resources) -> {:ok, resources}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Reads a resource by URI (`resources/read`)."
  @spec read_resource(client(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_resource(client, uri, opts \\ []) when is_binary(uri) do
    request(client, "resources/read", %{"uri" => uri}, opts)
  end

  @doc "Lists prompts exposed by the remote MCP server (`prompts/list`)."
  @spec list_prompts(client(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_prompts(client, opts \\ []) do
    case request(client, "prompts/list", %{}, opts) do
      {:ok, %{"prompts" => prompts}} when is_list(prompts) -> {:ok, prompts}
      {:ok, other} -> {:error, {:invalid_response, other}}
      {:error, _} = err -> err
    end
  end

  @doc "Sends an arbitrary JSON-RPC 2.0 request and awaits the matching response."
  @spec request(client(), String.t(), map() | nil, keyword()) :: {:ok, term()} | {:error, term()}
  def request(client, method, params \\ nil, opts \\ []) when is_binary(method) do
    timeout = Keyword.get(opts, :timeout, @default_request_timeout)
    GenServer.call(client, {:request, method, params, timeout}, timeout + 2_000)
  end

  @doc "Sends a JSON-RPC 2.0 notification (no response expected)."
  @spec notify(client(), String.t(), map() | nil) :: :ok | {:error, term()}
  def notify(client, method, params \\ nil) when is_binary(method) do
    GenServer.call(client, {:notify, method, params}, @default_request_timeout)
  end

  @doc "Returns server capabilities negotiated during `initialize`."
  @spec server_info(client()) :: map() | nil
  def server_info(client), do: GenServer.call(client, :server_info)

  @doc "Closes stdin, cancels the child process group, and stops the client."
  @spec close(client()) :: :ok
  def close(client) do
    GenServer.stop(client, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    command = Keyword.fetch!(opts, :command)
    args = Keyword.get(opts, :args, [])
    env = Keyword.get(opts, :env, [])
    cwd = Keyword.get(opts, :cwd)
    env_mode = Keyword.get(opts, :env_mode, :inherit)
    process_timeout = Keyword.get(opts, :process_timeout, @default_process_timeout)
    max_output_bytes = Keyword.get(opts, :max_output_bytes, 64 * 1024 * 1024)
    max_line_bytes = Keyword.get(opts, :max_line_bytes, 1024 * 1024)

    with {:ok, exe} <- Executable.resolve(command),
         {:ok, launch} <- Executable.prepare(exe, args, ""),
         launch = %{launch | env: launch.env ++ env},
         {:ok, job} <-
           ABProcess.start(launch,
             format: :lines,
             stdin: :open,
             cwd: cwd,
             env_mode: env_mode,
             timeout: process_timeout,
             max_output_bytes: max_output_bytes,
             max_line_bytes: max_line_bytes
           ) do
      state = %{
        job: job,
        next_id: 1,
        protocol_version: Keyword.get(opts, :protocol_version, Protocol.protocol_version()),
        client_info:
          Keyword.get(opts, :client_info, %{"name" => "agent_builder", "version" => "0.1.0"}),
        server_info: nil,
        negotiated_version: nil,
        notifications: [],
        buffered_responses: %{}
      }

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:server_info, _from, state) do
    {:reply, state.server_info, state}
  end

  def handle_call({:initialize, timeout}, _from, state) do
    params = %{
      "protocolVersion" => state.protocol_version,
      "capabilities" => %{},
      "clientInfo" => state.client_info
    }

    case do_request(state, "initialize", params, timeout) do
      {:ok, result, next_state} ->
        _ =
          write_message(next_state.job, Protocol.notification("notifications/initialized"), 2_000)

        final_state = %{
          next_state
          | server_info: Map.get(result, "serverInfo"),
            negotiated_version: Map.get(result, "protocolVersion")
        }

        {:reply, {:ok, result}, final_state}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}
    end
  end

  def handle_call({:request, method, params, timeout}, _from, state) do
    case do_request(state, method, params, timeout) do
      {:ok, result, next_state} -> {:reply, {:ok, result}, next_state}
      {:error, reason, next_state} -> {:reply, {:error, reason}, next_state}
    end
  end

  def handle_call({:notify, method, params}, _from, state) do
    msg = Protocol.notification(method, params)
    {:reply, write_message(state.job, msg, 5_000), state}
  end

  @impl true
  def terminate(_reason, %{job: job}) when is_pid(job) do
    _ = ABProcess.close_stdin(job)
    _ = ABProcess.cancel(job)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp do_request(state, method, params, timeout) do
    id = state.next_id
    state = %{state | next_id: id + 1}
    deadline = System.monotonic_time(:millisecond) + timeout
    msg = Protocol.request(id, method, params)

    case write_message(state.job, msg, deadline - System.monotonic_time(:millisecond)) do
      :ok ->
        await_response(state, id, deadline)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp write_message(job, msg, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + max(timeout_ms, 0)

    with {:ok, line} <- Protocol.encode_line(msg) do
      write_with_startup_retry(job, line, deadline)
    end
  end

  defp write_with_startup_retry(job, line, deadline) do
    case ABProcess.write(job, line) do
      :ok ->
        :ok

      {:error, :stdin_busy} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@stdin_ready_retry_ms)
          write_with_startup_retry(job, line, deadline)
        else
          {:error, :timeout}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_response(state, id, deadline) do
    case Map.pop(state.buffered_responses, id) do
      {nil, _} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout, state}
        else
          wait_ms = min(remaining, 60_000)

          case ABProcess.next(state.job, wait_ms) do
            {:ok, {:line, line}} ->
              handle_incoming_line(state, id, deadline, line)

            {:ok, {:exit, code}} ->
              {:error, {:process_exited, code}, state}

            {:error, :receive_timeout} ->
              await_response(state, id, deadline)

            {:error, reason} ->
              {:error, reason, state}
          end
        end

      {response, rest} ->
        deliver_response(response, %{state | buffered_responses: rest})
    end
  end

  defp handle_incoming_line(state, id, deadline, line) do
    trimmed = String.trim(line)

    case Protocol.decode(trimmed) do
      {:ok, %{"id" => ^id} = msg} ->
        deliver_response(msg, state)

      {:ok, %{"id" => other_id} = msg} when is_integer(other_id) or is_binary(other_id) ->
        if Map.has_key?(msg, "result") or Map.has_key?(msg, "error") do
          next_state = %{
            state
            | buffered_responses: Map.put(state.buffered_responses, other_id, msg)
          }

          await_response(next_state, id, deadline)
        else
          await_response(state, id, deadline)
        end

      {:ok, %{"method" => _} = notification} ->
        next_state = %{state | notifications: [notification | Enum.take(state.notifications, 63)]}
        await_response(next_state, id, deadline)

      _non_json_stderr_or_noise ->
        await_response(state, id, deadline)
    end
  end

  defp deliver_response(%{"result" => result}, state), do: {:ok, result, state}

  defp deliver_response(%{"error" => %{"code" => code, "message" => message} = err}, state) do
    {:error, {:mcp_error, code, message, Map.get(err, "data")}, state}
  end

  defp deliver_response(other, state), do: {:error, {:invalid_response, other}, state}
end
