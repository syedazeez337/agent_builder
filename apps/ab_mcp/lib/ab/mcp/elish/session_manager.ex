defmodule AB.MCP.Elish.SessionManager do
  @moduledoc """
  Supervised manager for long-running `elish` background sessions (`start`,
  `read`, `write`, `kill`, `list`) with `wait_for` regex and `port:<N>` TCP
  readiness checks.

  Launches every session via `AB.Process.start_job/2` so child trees inherit
  `WinDaemon` / `KILL_ON_JOB_CLOSE` Job Objects, bounded memory, and zero
  orphan leaks. Also owns the ETS cache table for `AB.MCP.Elish.Fetch`.
  """

  use GenServer

  alias AB.Observe.Label
  alias AB.Platform.Executable
  alias AB.Process, as: ABProcess
  alias AB.Tools.Elish.Parser

  @fetch_cache_table :ab_mcp_elish_fetch_cache
  @max_sessions 16
  @max_buffer_bytes 256 * 1024
  @max_heap_words 16_000_000
  @default_wait_timeout_ms 10_000
  @max_wait_timeout_ms 30_000

  @doc "Starts the supervised `AB.MCP.Elish.SessionManager`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    GenServer.start_link(
      __MODULE__,
      opts,
      name: name,
      spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
    )
  end

  @doc "Dispatches a `session` tool action (`start`, `read`, `write`, `kill`, `list`)."
  @spec call(map(), String.t(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def call(args, default_cwd, server \\ __MODULE__)
      when is_map(args) and is_binary(default_cwd) do
    action = Map.get(args, "action")

    timeout_ms =
      clamp_timeout(Map.get(args, "timeout_ms"), @default_wait_timeout_ms, @max_wait_timeout_ms)

    case action do
      "list" ->
        GenServer.call(server, :list, 5_000)

      "start" ->
        cmd = Map.get(args, "cmd")
        cwd = Parser.normalize_path(Map.get(args, "cwd") || default_cwd)
        wait_for = Map.get(args, "wait_for")

        if not is_binary(cmd) or String.trim(cmd) == "" do
          {:error, :missing_cmd}
        else
          with {:ok, info} <- GenServer.call(server, {:start, cmd, cwd}, 15_000) do
            maybe_wait_for(server, info["id"], wait_for, timeout_ms, info)
          end
        end

      "read" ->
        id = Map.get(args, "id")
        wait_for = Map.get(args, "wait_for")
        wait_ms = clamp_timeout(Map.get(args, "wait_ms"), 0, 10_000)

        with {:ok, _} <- validate_id(id) do
          cond do
            is_binary(wait_for) and wait_for != "" ->
              maybe_wait_for(server, id, wait_for, timeout_ms, nil)

            wait_ms > 0 ->
              wait_for_data(server, id, wait_ms)

            true ->
              GenServer.call(server, {:read, id}, 5_000)
          end
        end

      "write" ->
        id = Map.get(args, "id")
        input = Map.get(args, "input")
        wait_for = Map.get(args, "wait_for")
        wait_ms = clamp_timeout(Map.get(args, "wait_ms"), 0, 10_000)

        with {:ok, _} <- validate_id(id),
             true <- is_binary(input) or {:error, :missing_input},
             :ok <- GenServer.call(server, {:write, id, input}, 5_000) do
          cond do
            is_binary(wait_for) and wait_for != "" ->
              maybe_wait_for(server, id, wait_for, timeout_ms, nil)

            wait_ms > 0 ->
              wait_for_data(server, id, wait_ms)

            true ->
              GenServer.call(server, {:read, id}, 5_000)
          end
        end

      "kill" ->
        id = Map.get(args, "id")

        with {:ok, _} <- validate_id(id) do
          GenServer.call(server, {:kill, id}, 5_000)
        end

      other ->
        {:error, {:invalid_action, other}}
    end
  catch
    :exit, reason -> {:error, {:session_manager_unavailable, reason}}
  end

  # --- GenServer ---

  @impl GenServer
  def init(_opts) do
    Label.set(:ab_mcp_elish_session_manager)

    if :ets.whereis(@fetch_cache_table) == :undefined do
      :ets.new(@fetch_cache_table, [
        :named_table,
        :public,
        :set,
        {:read_concurrency, true},
        {:write_concurrency, :auto}
      ])
    end

    {:ok, %{sessions: %{}, seq: 0}}
  end

  @impl GenServer
  def handle_call(:list, _from, state) do
    items =
      state.sessions
      |> Enum.map(fn {id, s} ->
        %{
          "id" => id,
          "cmd" => s.cmd,
          "cwd" => s.cwd,
          "status" => Atom.to_string(s.status),
          "exit_code" => s.exit_code,
          "buffered_bytes" => byte_size(s.buffer)
        }
      end)
      |> Enum.sort_by(& &1["id"])

    {:reply, {:ok, %{"sessions" => items}}, state}
  end

  def handle_call({:start, cmd, cwd}, _from, state) do
    if map_size(state.sessions) >= @max_sessions do
      {:reply, {:error, :max_sessions_reached}, state}
    else
      {program, args} = resolve_command(cmd)
      seq = state.seq + 1
      id = "sess_#{seq}"

      with {:ok, exec} <- Executable.resolve(program),
           {:ok, launch} <- Executable.prepare(exec, args, []),
           {:ok, job} <-
             ABProcess.start(launch,
               cwd: cwd,
               env_mode: :inherit,
               stdin: :open,
               format: :bytes,
               timeout: 3_600_000,
               max_output_bytes: 4 * 1024 * 1024
             ) do
        entry = %{
          id: id,
          job: job,
          cmd: cmd,
          cwd: cwd,
          buffer: "",
          status: :running,
          exit_code: nil
        }

        next_state = %{state | seq: seq, sessions: Map.put(state.sessions, id, entry)}
        {:reply, {:ok, %{"id" => id, "status" => "running", "cwd" => cwd}}, next_state}
      else
        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  def handle_call({:read, id}, _from, state) do
    case Map.get(state.sessions, id) do
      nil ->
        {:reply, {:error, :unknown_session}, state}

      s ->
        s = drain_job(s)
        out = s.buffer
        updated = %{s | buffer: ""}
        next_state = %{state | sessions: Map.put(state.sessions, id, updated)}

        {:reply,
         {:ok,
          %{
            "id" => id,
            "status" => Atom.to_string(updated.status),
            "exit_code" => updated.exit_code,
            "output" => out
          }}, next_state}
    end
  end

  def handle_call({:peek, id}, _from, state) do
    case Map.get(state.sessions, id) do
      nil ->
        {:reply, {:error, :unknown_session}, state}

      s ->
        s = drain_job(s)
        next_state = %{state | sessions: Map.put(state.sessions, id, s)}

        {:reply,
         {:ok,
          %{
            "id" => id,
            "status" => Atom.to_string(s.status),
            "exit_code" => s.exit_code,
            "output" => s.buffer
          }}, next_state}
    end
  end

  def handle_call({:write, id, input}, _from, state) do
    case Map.get(state.sessions, id) do
      nil ->
        {:reply, {:error, :unknown_session}, state}

      %{status: :exited} ->
        {:reply, {:error, :session_exited}, state}

      s ->
        case ABProcess.write(s.job, input) do
          :ok -> {:reply, :ok, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:kill, id}, _from, state) do
    case Map.pop(state.sessions, id) do
      {nil, _} ->
        {:reply, {:error, :unknown_session}, state}

      {s, rest} ->
        _ = ABProcess.cancel(s.job)
        {:reply, {:ok, %{"id" => id, "killed" => true}}, %{state | sessions: rest}}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.sessions, fn {_id, s} ->
      _ = ABProcess.cancel(s.job)
    end)

    :ok
  end

  # --- Helpers ---

  defp drain_job(%{status: :exited} = s), do: s

  defp drain_job(s) do
    case ABProcess.next(s.job, 0) do
      {:ok, {:data, data}} ->
        buf = append_bounded(s.buffer, data)
        drain_job(%{s | buffer: buf})

      {:ok, {:line, line}} ->
        buf = append_bounded(s.buffer, line <> "\n")
        drain_job(%{s | buffer: buf})

      {:ok, {:exit, code}} ->
        %{s | status: :exited, exit_code: code}

      {:error, :receive_timeout} ->
        s

      {:error, _reason} ->
        %{s | status: :exited, exit_code: -1}
    end
  end

  defp append_bounded(buf, chunk) do
    combined = buf <> chunk

    if byte_size(combined) <= @max_buffer_bytes do
      combined
    else
      binary_part(combined, byte_size(combined) - @max_buffer_bytes, @max_buffer_bytes)
    end
  end

  defp maybe_wait_for(_server, _id, nil, _timeout_ms, info), do: {:ok, info}
  defp maybe_wait_for(_server, _id, "", _timeout_ms, info), do: {:ok, info}

  defp maybe_wait_for(server, id, "port:" <> port_str, timeout_ms, _info) do
    case Integer.parse(String.trim(port_str)) do
      {port, ""} when port > 0 and port <= 65_535 ->
        deadline = System.monotonic_time(:millisecond) + timeout_ms
        poll_port(server, id, port, deadline)

      _ ->
        {:error, {:invalid_port, port_str}}
    end
  end

  defp maybe_wait_for(server, id, regex_str, timeout_ms, _info) do
    case Regex.compile(regex_str, [:unicode]) do
      {:ok, regex} ->
        deadline = System.monotonic_time(:millisecond) + timeout_ms
        poll_regex(server, id, regex, deadline)

      {:error, _} ->
        {:error, {:invalid_wait_for_regex, regex_str}}
    end
  end

  defp poll_port(server, id, port, deadline) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 100) do
      {:ok, sock} ->
        :gen_tcp.close(sock)

        with {:ok, read_res} <- GenServer.call(server, {:read, id}, 5_000) do
          {:ok, Map.put(read_res, "ready", true)}
        end

      {:error, _} ->
        if System.monotonic_time(:millisecond) >= deadline do
          with {:ok, read_res} <- GenServer.call(server, {:read, id}, 5_000) do
            {:ok, Map.put(read_res, "ready", false)}
          end
        else
          receive do
          after
            25 -> poll_port(server, id, port, deadline)
          end
        end
    end
  end

  defp poll_regex(server, id, regex, deadline) do
    case GenServer.call(server, {:peek, id}, 5_000) do
      {:ok, %{"output" => out, "status" => status}} ->
        cond do
          Regex.match?(regex, out) ->
            with {:ok, read_res} <- GenServer.call(server, {:read, id}, 5_000) do
              {:ok, Map.put(read_res, "matched", true)}
            end

          status == "exited" or System.monotonic_time(:millisecond) >= deadline ->
            with {:ok, read_res} <- GenServer.call(server, {:read, id}, 5_000) do
              {:ok, Map.put(read_res, "matched", false)}
            end

          true ->
            receive do
            after
              20 -> poll_regex(server, id, regex, deadline)
            end
        end

      {:error, _} = err ->
        err
    end
  end

  defp wait_for_data(server, id, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    poll_data(server, id, deadline)
  end

  defp poll_data(server, id, deadline) do
    case GenServer.call(server, {:read, id}, 5_000) do
      {:ok, %{"output" => out, "status" => status} = res} ->
        if out != "" or status == "exited" or System.monotonic_time(:millisecond) >= deadline do
          {:ok, res}
        else
          receive do
          after
            20 -> poll_data(server, id, deadline)
          end
        end

      {:error, _} = err ->
        err
    end
  end

  defp resolve_command(cmd) do
    case Parser.parse(cmd) do
      {:ok, {:chain, [{:start, [%{argv: [program | args], redirects: []}]}]}} ->
        case Executable.resolve(program) do
          {:ok, %Executable{path: resolved}} -> {resolved, args}
          _ -> shell_wrap(cmd)
        end

      _ ->
        shell_wrap(cmd)
    end
  end

  defp shell_wrap(cmd) do
    if match?({:win32, _}, :os.type()) do
      case Executable.resolve("pwsh") do
        {:ok, %Executable{path: p}} ->
          {p, ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd]}

        _ ->
          {"powershell.exe", ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd]}
      end
    else
      case Executable.resolve("bash") do
        {:ok, %Executable{path: p}} -> {p, ["-lc", cmd]}
        _ -> {"sh", ["-c", cmd]}
      end
    end
  end

  defp validate_id(id) when is_binary(id) and id != "", do: {:ok, id}
  defp validate_id(_), do: {:error, :missing_session_id}

  defp clamp_timeout(nil, default, _max), do: default
  defp clamp_timeout(v, _default, max_v) when is_integer(v) and v >= 0, do: min(v, max_v)
  defp clamp_timeout(_, default, _max), do: default
end
