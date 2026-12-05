defmodule AB.Web.Layouts do
  @moduledoc """
  Root HTML layout for `ab_web`.

  Loads Phoenix and Phoenix LiveView prebuilt browser bundles served directly
  from dependency `priv/static` via `Plug.Static`, plain CSS design tokens and
  stylesheets, and plain ES module hooks without any bundler.
  """

  use Phoenix.Component

  def root(assigns) do
    assigns =
      assigns
      |> assign_new(:page_title, fn -> "Agent Builder" end)
      |> assign_new(:theme, fn -> "light" end)

    ~H"""
    <!DOCTYPE html>
    <html lang="en" data-theme={@theme}>
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>{@page_title} · Agent Builder</title>
        <link rel="stylesheet" href="/assets/css/tokens.css" />
        <link rel="stylesheet" href="/assets/css/base.css" />
        <link rel="stylesheet" href="/assets/css/components.css" />
        <link rel="stylesheet" href="/assets/css/console.css" />
        <script defer src="/assets/vendor/phoenix/phoenix.min.js"></script>
        <script defer src="/assets/vendor/live_view/phoenix_live_view.min.js"></script>
        <script type="module" src="/assets/js/app.js"></script>
      </head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end
end
