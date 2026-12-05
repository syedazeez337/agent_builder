defmodule AB.Web.ServerPlug do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  alias AB.HTTP

  @cookie_name "_ab_http_token"
  @auth_path "/_auth"

  @doc "Returns the session cookie name used for browser authentication."
  @spec cookie_name() :: String.t()
  def cookie_name, do: @cookie_name

  @doc "Returns the local browser cookie-handoff path."
  @spec auth_path() :: String.t()
  def auth_path, do: @auth_path

  @impl Plug
  def init(opts) do
    %{
      server_id: Keyword.fetch!(opts, :server_id),
      endpoint_opts: AB.Web.Endpoint.init([])
    }
  end

  @impl Plug
  def call(%Plug.Conn{request_path: @auth_path, method: "GET"} = conn, %{server_id: server_id}) do
    conn = fetch_query_params(conn)
    token = Map.get(conn.query_params, "token")
    next = sanitize_next(Map.get(conn.query_params, "next"))

    case verify_token(server_id, token) do
      {:ok, _session} ->
        conn
        |> put_resp_cookie(@cookie_name, token,
          http_only: true,
          same_site: "Strict",
          path: "/"
        )
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("referrer-policy", "no-referrer")
        |> put_resp_header("location", next)
        |> send_resp(302, "")
        |> halt()

      {:error, _reason} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_content_type("application/json")
        |> send_resp(401, JSON.encode!(%{"error" => "unauthorized"}))
        |> halt()
    end
  end

  def call(conn, %{endpoint_opts: endpoint_opts}) do
    AB.Web.Endpoint.call(conn, endpoint_opts)
  end

  defp verify_token(server_id, token) when is_binary(token) and byte_size(token) > 0 do
    HTTP.verify_token(server_id, token)
  end

  defp verify_token(_server_id, _token), do: {:error, :missing_token}

  defp sanitize_next(path) when is_binary(path) do
    if String.starts_with?(path, "/") and not String.starts_with?(path, "//") and
         not String.contains?(path, ["\r", "\n", "\\"]) do
      path
    else
      "/console"
    end
  end

  defp sanitize_next(_), do: "/console"
end
