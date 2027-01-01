defmodule AB.LSP.Client do
  @moduledoc """
  Supervised JSON-RPC stdio client for Language Server Protocol plugins (Rung 26).

  Supports both real external language servers over `AB.Process` (`:command` + `:args`)
  and injectable transports (`:transport_pid`) for deterministic cross-OS testing.
  Enforces explicit per-request timeouts, bounded heap size, process labeling,
  and `:telemetry` events.
  """

  use GenServer

  alias AB.LSP.Framing
  alias AB.Platform.Executable

  @default_timeout_ms 10_000
  @max_heap_words 8_000_000

  @type client :: pid() | {:via, Registry, {AB.LSP.Registry, String.t()}}

  @doc "Starts an LSP client process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name =
      case Keyword.get(opts, :id) do
        nil -> nil
        id -> {:via, Registry, {AB.LSP.Registry, id}}
      end

    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Sends an LSP `initialize` request followed by `initialized` notification."
  @spec initialize(client(), String.t(), timeout()) :: {:ok, map()} | {:error, term()}
  def initialize(client, root_uri, timeout \\ @default_timeout_ms) do
    params = %{
      "processId" => nil,
      "rootUri" => root_uri,
      "capabilities" => %{
        "textDocument" => %{
          "documentSymbol" => %{"hierarchicalDocumentSymbolSupport" => true},
          "definition" => %{},
          "references" => %{},
          "callHierarchy" => %{}
        }
      }
    }

    with {:ok, result} <- request(client, "initialize", params, timeout),
         :ok <- notify(client, "initialized", %{}) do
      {:ok, result}
    end
  end

  @doc "Requests `textDocument/documentSymbol` for `uri`."
  @spec document_symbols(client(), String.t(), timeout()) :: {:ok, list()} | {:error, term()}
  def document_symbols(client, uri, timeout \\ @default_timeout_ms) do
    request(client, "textDocument/documentSymbol", %{"textDocument" => %{"uri" => uri}}, timeout)
  end

  @doc "Requests `textDocument/definition` at 0-based `line` and `character`."
  @spec definition(client(), String.t(), non_neg_integer(), non_neg_integer(), timeout()) ::
          {:ok, term()} | {:error, term()}
  def definition(client, uri, line, character, timeout \\ @default_timeout_ms) do
    params = %{
      "textDocument" => %{"uri" => uri},
      "position" => %{"line" => line, "character" => character}
    }

    request(client, "textDocument/definition", params, timeout)
  end

  @doc "Requests `textDocument/references` at 0-based `line` and `character`."
  @spec references(client(), String.t(), non_neg_integer(), non_neg_integer(), timeout()) ::
          {:ok, term()} | {:error, term()}
  def references(client, uri, line, character, timeout \\ @default_timeout_ms) do
    params = %{
      "textDocument" => %{"uri" => uri},
      "position" => %{"line" => line, "character" => character},
      "context" => %{"includeDeclaration" => true}
    }

    request(client, "textDocument/references", params, timeout)
  end

  @doc "Requests `textDocument/prepareCallHierarchy`."
  @spec prepare_call_hierarchy(
          client(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          timeout()
        ) :: {:ok, list()} | {:error, term()}
  def prepare_call_hierarchy(client, uri, line, character, timeout \\ @default_timeout_ms) do
    params = %{
      "textDocument" => %{"uri" => uri},
      "position" => %{"line" => line, "character" => character}
    }

    request(client, "textDocument/prepareCallHierarchy", params, timeout)
  end

  @doc "Requests `callHierarchy/outgoingCalls` for a prepared call hierarchy item."
  @spec outgoing_calls(client(), map(), timeout()) :: {:ok, list()} | {:error, term()}
  def outgoing_calls(client, item, timeout \\ @default_timeout_ms) when is_map(item) do
    request(client, "callHierarchy/outgoingCalls", %{"item" => item}, timeout)
  end

  @doc "Requests `callHierarchy/incomingCalls` for a prepared call hierarchy item."
  @spec incoming_calls(client(), map(), timeout()) :: {:ok, list()} | {:error, term()}
  def incoming_calls(client, item, timeout \\ @default_timeout_ms) when is_map(item) do
    request(client, "callHierarchy/incomingCalls", %{"item" => item}, timeout)
  end

  @doc "Sends a raw JSON-RPC request with explicit timeout."
  @spec request(client(), String.t(), map(), timeout()) :: {:ok, term()} | {:error, term()}
  def request(client, method, params \\ %{}, timeout \\ @default_timeout_ms)
      when is_binary(method) and is_map(params) do
    GenServer.call(client, {:request, method, params, timeout}, timeout + 1_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:client_down, reason}}
  end

  @doc "Sends a JSON-RPC notification."
  @spec notify(client(), String.t(), map()) :: :ok | {:error, term()}
  def notify(client, method, params \\ %{}) when is_binary(method) and is_map(params) do
    GenServer.call(client, {:notify, method, params}, 5_000)
  catch
    :exit, reason -> {:error, {:client_down, reason}}
  end

  @doc "Gracefully shuts down the language server."
  @spec shutdown(client()) :: :ok
  def shutdown(client) do
    _ = request(client, "shutdown", %{}, 3_000)
    _ = notify(client, "exit", %{})
    GenServer.stop(client, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    server_name = Keyword.get(opts, :server_name, "lsp")
    Process.set_label({:ab_lsp_client, server_name})

    case start_transport(opts) do
      {:ok, transport} ->
        {:ok,
         %{
           server_name: server_name,
           transport: transport,
           buffer: "",
           next_id: 1,
           pending: %{}
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:request, method, params, timeout}, from, state) do
    id = state.next_id
    payload = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    case write_message(state.transport, payload) do
      :ok ->
        timer_ref = Process.send_after(self(), {:request_timeout, id}, timeout)
        pending = Map.put(state.pending, id, %{from: from, method: method, timer: timer_ref})
        {:noreply, %{state | next_id: id + 1, pending: pending}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:notify, method, params}, _from, state) do
    payload = %{"jsonrpc" => "2.0", "method" => method, "params" => params}
    {:reply, write_message(state.transport, payload), state}
  end

  @impl true
  def handle_info({:lsp_data, bytes}, state) when is_binary(bytes) do
    case Framing.decode(state.buffer <> bytes) do
      {:ok, messages, rest} ->
        next_state =
          Enum.reduce(messages, %{state | buffer: rest}, &dispatch_incoming(&1, &2))

        {:noreply, next_state}

      {:error, reason} ->
        fail_all_pending(state.pending, {:protocol_error, reason})
        {:stop, {:protocol_error, reason}, %{state | pending: %{}}}
    end
  end

  def handle_info({:request_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        {:noreply, state}

      {%{from: from, method: method}, rest} ->
        :telemetry.execute([:ab, :lsp, :request], %{count: 1}, %{
          server: state.server_name,
          method: method,
          outcome: :timeout,
          rung: 26
        })

        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending: rest}}
    end
  end

  def handle_info({:lsp_closed, reason}, state) do
    fail_all_pending(state.pending, {:transport_closed, reason})
    {:stop, :normal, %{state | pending: %{}}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, reason}, state) do
    fail_all_pending(state.pending, {:transport_down, reason})
    {:stop, :normal, %{state | pending: %{}}}
  end

  @impl true
  def terminate(_reason, state) do
    fail_all_pending(state.pending, :client_stopped)
    close_transport(state.transport)
    :ok
  end

  defp dispatch_incoming(%{"id" => id} = msg, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {%{from: from, method: method, timer: timer}, rest} ->
        Process.cancel_timer(timer)

        reply =
          cond do
            Map.has_key?(msg, "error") -> {:error, {:lsp_error, msg["error"]}}
            true -> {:ok, Map.get(msg, "result")}
          end

        :telemetry.execute([:ab, :lsp, :request], %{count: 1}, %{
          server: state.server_name,
          method: method,
          outcome: if(match?({:ok, _}, reply), do: :ok, else: :error),
          rung: 26
        })

        GenServer.reply(from, reply)
        %{state | pending: rest}
    end
  end

  defp dispatch_incoming(_notification, state), do: state

  defp fail_all_pending(pending, reason) do
    Enum.each(pending, fn {_id, %{from: from, timer: timer}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, reason})
    end)
  end

  defp start_transport(opts) do
    cond do
      pid = Keyword.get(opts, :transport_pid) ->
        Process.monitor(pid)
        send(pid, {:lsp_attach, self()})
        {:ok, {:pid, pid}}

      cmd = Keyword.get(opts, :command) ->
        args = Keyword.get(opts, :args, [])
        cwd = Keyword.get(opts, :cwd)

        with {:ok, exe} <- Executable.resolve(cmd),
             {:ok, launch} <- Executable.prepare(exe, args, ""),
             {:ok, job} <-
               AB.Process.start(launch,
                 format: :bytes,
                 stdin: :open,
                 cwd: cwd,
                 timeout: 3_600_000
               ) do
          parent = self()
          Process.monitor(job)

          reader =
            spawn_link(fn ->
              pump_process_output(job, parent)
            end)

          {:ok, {:process, job, reader}}
        end

      true ->
        {:error, :missing_transport}
    end
  end

  defp pump_process_output(job, parent) do
    case AB.Process.next(job, 60_000) do
      {:ok, {:data, bytes}} ->
        send(parent, {:lsp_data, bytes})
        pump_process_output(job, parent)

      {:ok, {:exit, status}} ->
        send(parent, {:lsp_closed, {:exit, status}})

      {:error, :timeout} ->
        pump_process_output(job, parent)

      {:error, reason} ->
        send(parent, {:lsp_closed, reason})
    end
  end

  defp write_message({:pid, pid}, msg) do
    with {:ok, frame} <- Framing.encode(msg) do
      send(pid, {:lsp_send, frame})
      :ok
    end
  end

  defp write_message({:process, job, _reader}, msg) do
    with {:ok, frame} <- Framing.encode(msg) do
      AB.Process.write(job, frame)
    end
  end

  defp close_transport({:process, job, _reader}) do
    _ = AB.Process.cancel(job)
    :ok
  end

  defp close_transport(_), do: :ok
end
