defmodule AB.Web.HealthController do
  @moduledoc false
  use Phoenix.Controller, formats: [:json]

  def index(conn, _params) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(%{"status" => "ok", "app" => "ab_web"}))
  end
end
