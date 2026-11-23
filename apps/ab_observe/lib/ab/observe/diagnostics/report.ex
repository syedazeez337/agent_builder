defmodule AB.Observe.Diagnostics.Report do
  @moduledoc """
  The results of a diagnostics run. `:status` is the worst status of any
  check: `:error` over `:warn` over `:ok`. An empty run is `:ok`.
  """

  @enforce_keys [:status, :results]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          status: AB.Observe.Diagnostics.Check.status(),
          results: [AB.Observe.Diagnostics.Result.t()]
        }
end
