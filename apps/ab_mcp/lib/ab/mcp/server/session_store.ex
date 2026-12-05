defmodule AB.MCP.Server.SessionStore do
  @moduledoc """
  Bounded session table for stateful Streamable HTTP MCP servers.

  Tracks `MCP-Session-Id` -> `AB.MCP.Server.Handler.t()` state across HTTP
  requests with a maximum session count to bound memory usage.
  """

  use GenServer

  alias AB.Data.ID
  alias AB.MCP.Server.Handler

  @default_max_sessions 256

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Creates a new MCP session initialized from a base `Handler` template."
  @spec create(Handler.t(), GenServer.server()) ::
          {:ok, String.t()} | {:error, :max_sessions}
  def create(%Handler{} = handler, server \\ __MODULE__) do
    GenServer.call(server, {:create, handler})
  end

  @doc "Fetches the handler state for an active session ID."
  @spec fetch(String.t(), GenServer.server()) :: {:ok, Handler.t()} | {:error, :not_found}
  def fetch(session_id, server \\ __MODULE__) when is_binary(session_id) do
    GenServer.call(server, {:fetch, session_id})
  end

  @doc "Updates the handler state for an active session ID."
  @spec update(String.t(), Handler.t(), GenServer.server()) :: :ok | {:error, :not_found}
  def update(session_id, %Handler{} = handler, server \\ __MODULE__)
      when is_binary(session_id) do
    GenServer.call(server, {:update, session_id, handler})
  end

  @doc "Terminates a session ID."
  @spec delete(String.t(), GenServer.server()) :: :ok | {:error, :not_found}
  def delete(session_id, server \\ __MODULE__) when is_binary(session_id) do
    GenServer.call(server, {:delete, session_id})
  end

  @impl true
  def init(opts) do
    max_sessions = Keyword.get(opts, :max_sessions, @default_max_sessions)
    {:ok, %{sessions: %{}, max_sessions: max_sessions}}
  end

  @impl true
  def handle_call({:create, handler}, _from, state) do
    if map_size(state.sessions) >= state.max_sessions do
      {:reply, {:error, :max_sessions}, state}
    else
      session_id = ID.new!(prefix: "mcp")

      {:reply, {:ok, session_id},
       %{state | sessions: Map.put(state.sessions, session_id, handler)}}
    end
  end

  def handle_call({:fetch, session_id}, _from, state) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, handler} -> {:reply, {:ok, handler}, state}
      :error -> {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:update, session_id, handler}, _from, state) do
    if Map.has_key?(state.sessions, session_id) do
      {:reply, :ok, %{state | sessions: Map.put(state.sessions, session_id, handler)}}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:delete, session_id}, _from, state) do
    if Map.has_key?(state.sessions, session_id) do
      {:reply, :ok, %{state | sessions: Map.delete(state.sessions, session_id)}}
    else
      {:reply, {:error, :not_found}, state}
    end
  end
end
