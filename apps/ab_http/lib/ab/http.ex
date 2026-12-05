defmodule AB.HTTP do
  @moduledoc """
  Loopback-only HTTP server and security plugs for agent_builder (rung 14).

  Built on pure-Elixir Bandit and Plug with:

    * Strict loopback binding (`127.0.0.1` and `::1`, never `0.0.0.0` or `::`),
      implemented in `AB.HTTP.Bind`.
    * Strict `Host` header validation against DNS rebinding and port confusion,
      implemented in `AB.HTTP.Host` and `AB.HTTP.Plug.HostCheck`.
    * Per-session access tokens compared in constant time via SHA-256 digests
      without storing or logging plaintext secrets, implemented in
      `AB.HTTP.Token`, `AB.HTTP.SessionStore` and `AB.HTTP.Plug.RequireToken`.
    * Request header and request-target bounds at both the Bandit socket layer
      and `AB.HTTP.Plug.HeaderLimits`, plus defensive response headers in
      `AB.HTTP.Plug.SecurityHeaders`.
    * Supervised endpoints (`AB.HTTP.Server`) with isolated connection crash
      boundaries, supervisor-owned ETS state and `AB.Observe` telemetry and
      process labels.

  ## Events emitted by this app

    * `[:ab, :http, :server, :started]`: server listeners registered and ready.
    * `[:ab, :http, :request, :start | :stop | :exception]`: request span.
    * `[:ab, :http, :headers, :rejected]`: oversized or excessive headers.
    * `[:ab, :http, :host, :rejected]`: missing, malformed, foreign or wrong-port Host.
    * `[:ab, :http, :auth, :accepted]`: access token verified.
    * `[:ab, :http, :auth, :rejected]`: access token refused.
    * `[:ab, :http, :session, :issued | :revoked | :swept]`: session lifecycle.
  """

  alias AB.HTTP.Bind
  alias AB.HTTP.Server
  alias AB.HTTP.ServerManager
  alias AB.HTTP.Session
  alias AB.HTTP.SessionStore
  alias AB.HTTP.Token
  alias AB.Observe.Label

  @doc """
  Starts a supervised `AB.HTTP.Server` under `AB.HTTP.ServerSupervisor`.

  Managed endpoints are tracked by `AB.HTTP.StateKeeper` and automatically
  restored by `AB.HTTP.ServerManager` if `AB.HTTP.Registry` or
  `AB.HTTP.ServerSupervisor` restarts. Callers with their own supervision tree
  may also embed `{AB.HTTP.Server, opts}` directly as a child.
  """
  @spec start_server(keyword()) ::
          DynamicSupervisor.on_start_child()
          | {:error, Server.validation_error() | :init_timeout | term()}
  def start_server(opts) do
    ServerManager.start_server(opts)
  end

  @doc "Stops a server started under `AB.HTTP.ServerSupervisor` by PID or server ID."
  @spec stop_server(pid() | Label.id()) :: :ok | {:error, :not_found}
  def stop_server(pid_or_id) do
    ServerManager.stop_server(pid_or_id)
  end

  @doc "Returns live listener info (bound IP, port, URL) for a running server."
  @spec server_info(Server.server_ref()) :: {:ok, Server.server_info()} | {:error, term()}
  def server_info(server), do: Server.info(server)

  @doc "Issues a new per-session access token on a server or session store."
  @spec issue_token(Server.server_ref(), [SessionStore.issue_option()]) ::
          {:ok, String.t(), Session.t()} | {:error, term()}
  def issue_token(server, opts \\ []), do: Server.issue_token(server, opts)

  @doc "Revokes a session token on a server by raw token or `{:id, session_id}`."
  @spec revoke_token(Server.server_ref(), String.t() | {:id, String.t()}) ::
          :ok | {:error, term()}
  def revoke_token(server, token_or_id), do: Server.revoke_token(server, token_or_id)

  @doc "Verifies a candidate access token against a running server."
  @spec verify_token(Server.server_ref(), term()) ::
          {:ok, Session.t() | :static} | {:error, term()}
  def verify_token(server, token), do: Server.verify_token(server, token)

  @doc "Generates a cryptographically random URL-safe access token."
  @spec generate_token(16..128) :: String.t()
  def generate_token(byte_length \\ 32), do: Token.generate(byte_length)

  @doc "Compares two binaries in constant time without leaking length."
  @spec secure_compare(term(), term()) :: boolean()
  def secure_compare(left, right), do: Token.secure_compare(left, right)

  @doc "Returns true only for `{127, 0, 0, 1}` and `{0, 0, 0, 0, 0, 0, 0, 1}`."
  @spec loopback_ip?(term()) :: boolean()
  def loopback_ip?(ip), do: Bind.loopback_ip?(ip)
end
