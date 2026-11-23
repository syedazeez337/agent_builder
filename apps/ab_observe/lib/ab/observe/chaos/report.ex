defmodule AB.Observe.Chaos.Report do
  @moduledoc """
  The outcome of `AB.Observe.Chaos.run/2`.

  * `:seed` - reproduces the victim sequence when passed back as `:seed`.
  * `:kills` - each victim's `:path` (child ids from the root), `:pid` and
    `:type`, in kill order.
  * `:converged?` - true when the tree came back healthy within the deadline
    and no restart intensity was exceeded.
  * `:root_alive?` - whether the root supervisor survived.
  * `:convergence_ms` - real time from the last kill to convergence.
  * `:load_runs` and `:load_failures` - completed and failed load calls.
  * `:intensity_exceeded` - paths of supervisors that restarted outside the
    configured strategy's response to a kill.
  * `:failure` - `nil`, or why the run did not converge, for example
    `{:root_down, reason}`, `{:not_converged, last_problem}`,
    `{:intensity_exceeded, paths}`, `:no_candidates` or `:noproc`.
  """

  defstruct seed: nil,
            kills: [],
            converged?: false,
            root_alive?: false,
            convergence_ms: nil,
            load_runs: 0,
            load_failures: 0,
            intensity_exceeded: [],
            failure: nil

  @type kill :: %{path: [term()], pid: pid(), type: :worker | :supervisor}
  @type t :: %__MODULE__{
          seed: integer() | nil,
          kills: [kill()],
          converged?: boolean(),
          root_alive?: boolean(),
          convergence_ms: non_neg_integer() | nil,
          load_runs: non_neg_integer(),
          load_failures: non_neg_integer(),
          intensity_exceeded: [[term()]],
          failure: term()
        }
end
