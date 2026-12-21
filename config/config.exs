import Config

# Dependencies allowed to ship native code despite the audit. Each entry needs a
# reason and a link to the decision that approved it. Empty by design.
config :ab_platform, native_allowlist: []

config :phoenix, :json_library, JSON

config :ab_web, AB.Web.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "127.0.0.1"],
  http: [ip: {127, 0, 0, 1}, port: 0],
  check_origin: {AB.Web, :check_origin, []},
  secret_key_base: "ab_web_local_loopback_secret_key_base_0123456789abcdef0123456789abcdef",
  live_view: [signing_salt: "ab_web_lv_salt"],
  pubsub_server: AB.Web.PubSub,
  render_errors: [formats: [html: AB.Web.ErrorHTML], layout: false],
  server: false

import_config "#{config_env()}.exs"
