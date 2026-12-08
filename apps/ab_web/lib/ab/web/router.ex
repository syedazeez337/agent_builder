defmodule AB.Web.Router do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {AB.Web.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", AB.Web do
    pipe_through(:browser)

    live("/", ConsoleLive, :index)
    live("/console", ConsoleLive, :index)
    live("/gallery", GalleryLive, :index)
    live("/explorer", ExplorerLive, :index)
    live("/explorer/visualizations", VisualizationsLive, :index)
  end

  scope "/", AB.Web do
    pipe_through(:api)

    get("/healthz", HealthController, :index)
  end
end
