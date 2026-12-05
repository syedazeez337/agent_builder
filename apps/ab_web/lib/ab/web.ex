defmodule AB.Web do
  @moduledoc """
  Public facade for the loopback UI shell, component kit (Rung 15), and live
  factory console (Rung 16).

  Mounts `AB.Web.Endpoint` behind `AB.HTTP.start_server/1` so every HTTP and
  LiveView connection inherits loopback binding, Host-header DNS-rebinding
  refusal, and per-session access token enforcement from Rung 14.
  """

  alias AB.HTTP

  @doc """
  Starts a loopback `AB.HTTP.Server` serving `AB.Web.Endpoint` with Rung 14
  Host-header and per-session access token protection.

  Accepts both `Authorization: Bearer <token>` and the `_ab_http_token` cookie
  by default so browser subresources and LiveView WebSocket upgrades inherit
  the same per-session token verification.
  """
  @spec start_server(keyword()) :: DynamicSupervisor.on_start_child() | {:error, term()}
  def start_server(opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:plug, {AB.Web.Endpoint, []})
      |> Keyword.put_new(:port, 0)
      |> Keyword.put_new(:token_sources, [:bearer, {:cookie, "_ab_http_token"}])

    HTTP.start_server(opts)
  end

  @doc """
  Origin check callback for `AB.Web.Endpoint` LiveView WebSockets.

  Permits only loopback origins (`127.0.0.1`, `localhost`, `::1`) over `http`
  or `https` across ephemeral local ports, while refusing foreign origins.
  """
  @spec check_origin(URI.t()) :: boolean()
  def check_origin(%URI{scheme: scheme, host: host})
      when scheme in ["http", "https"] and host in ["127.0.0.1", "localhost", "::1"] do
    true
  end

  def check_origin(_uri), do: false

  @doc "Stops a running `AB.Web` loopback server."
  @spec stop_server(pid() | term()) :: :ok | {:error, :not_found}
  def stop_server(server), do: HTTP.stop_server(server)
end
