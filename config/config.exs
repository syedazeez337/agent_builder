import Config

# Dependencies allowed to ship native code despite the audit. Each entry needs a
# reason and a link to the decision that approved it. Empty by design.
config :ab_policy, native_allowlist: []

import_config "#{config_env()}.exs"
