defmodule AB.Web.Endpoint do
  @moduledoc """
  Phoenix LiveView endpoint for `ab_web` (Rungs 15 and 16).

  Serves prebuilt `phoenix.min.js` and `phoenix_live_view.min.js` directly from
  dependency `priv/static` directories plus plain CSS and ES module hooks from
  `apps/ab_web/priv/static` with no JavaScript bundler.
  """

  use Phoenix.Endpoint, otp_app: :ab_web

  @session_options [
    store: :cookie,
    key: "_ab_web_session",
    signing_salt: "ab_web_sess_salt",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false
  )

  plug(Plug.Static,
    at: "/assets/vendor/phoenix",
    from: {:phoenix, "priv/static"},
    gzip: false,
    only: ~w(phoenix.min.js phoenix.js)
  )

  plug(Plug.Static,
    at: "/assets/vendor/live_view",
    from: {:phoenix_live_view, "priv/static"},
    gzip: false,
    only: ~w(phoenix_live_view.min.js phoenix_live_view.js)
  )

  plug(Plug.Static,
    at: "/assets",
    from: :ab_web,
    gzip: false,
    only: ~w(css js)
  )

  plug(AB.HTTP.Plug.SecurityHeaders)

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: JSON
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(AB.Web.Router)
end
