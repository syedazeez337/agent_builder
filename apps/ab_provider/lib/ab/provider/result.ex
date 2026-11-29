defmodule AB.Provider.Result do
  @moduledoc "Completed assistant content, stop reason and optional reported usage."

  @enforce_keys [:content, :stop_reason]
  defstruct [:content, :stop_reason, :usage, :target]

  @type t :: %__MODULE__{
          content: [AB.Provider.content()],
          stop_reason: AB.Provider.stop_reason(),
          usage: AB.Provider.Usage.t() | nil,
          target: atom() | nil
        }
end
