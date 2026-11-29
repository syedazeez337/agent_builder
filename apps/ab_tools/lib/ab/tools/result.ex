defmodule AB.Tools.Result do
  @moduledoc """
  Result envelope returned on a successful `AB.Tools.dispatch/4` call.

  When `untrusted` is `true`, `output` is an `AB.Tools.Untrusted` struct that
  delimits and labels external content as data, never as instructions.
  """

  alias AB.Data.ID
  alias AB.Tools.Untrusted

  @enforce_keys [:intent_id, :tool, :output]
  defstruct [:intent_id, :tool, :output, untrusted: true]

  @type t :: %__MODULE__{
          intent_id: ID.t(),
          tool: String.t(),
          output: Untrusted.t() | term(),
          untrusted: boolean()
        }
end
