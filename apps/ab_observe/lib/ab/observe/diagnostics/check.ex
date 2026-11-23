defmodule AB.Observe.Diagnostics.Check do
  @moduledoc """
  Behaviour for a diagnostic check run by `AB.Observe.Diagnostics.run/2`.

  A check inspects one aspect of the environment and returns a status, a
  one-line summary for people and a details map for machines. Details must
  be JSON-encodable (strings, numbers, booleans, `nil`, lists and maps with
  atom or string keys) and must never contain secrets.

  Checks run in their own supervised task with a timeout, so a check that
  raises, exits or hangs becomes an `:error` result instead of taking the
  runner down.
  """

  @type status :: :ok | :warn | :error

  @doc "A short stable name, such as `\"system\"`."
  @callback name() :: String.t()

  @doc "Runs the check with the runner's `:check_options`."
  @callback run(keyword()) :: {status(), String.t(), map()}
end
