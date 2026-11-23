defmodule AB.Observe do
  @moduledoc """
  Observability and the all-weather test kit.

  Production code uses:

  * `AB.Observe.Telemetry` for `:telemetry` spans and events with standard
    metadata.
  * `AB.Observe.Log` for Logger metadata (`:rung`, `:run`, `:agent`), the
    JSON-lines formatter and rotating file handlers.
  * `AB.Observe.Label` for process labels.
  * `AB.Observe.Clock` for time, so tests can swap in `AB.Observe.Clock.Test`.
  * `AB.Observe.Fault.point/2` at named injection points. A point is a single
    `:persistent_term` lookup until a test enables it.
  * `AB.Observe.Diagnostics` for environment checks.

  Tests also use `AB.Observe.Telemetry.Collector`, `AB.Observe.Fault`,
  `AB.Observe.Weather` and `AB.Observe.Chaos`.

  ## Events emitted by this app

  * `[:ab, :observe, :fault, :triggered]`: an injected fault fired.
  * `[:ab, :observe, :chaos, :kill]`: the chaos helper killed a process.
  * `[:ab, :observe, :chaos, :run]`: a chaos run finished.
  * `[:ab, :observe, :diagnostics, :check]`: a diagnostic check finished.
  """
end
