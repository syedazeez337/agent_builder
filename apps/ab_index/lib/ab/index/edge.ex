defmodule AB.Index.Edge do
  @moduledoc """
  Directed edge in the call or module dependency graph with explicit confidence and provenance.
  """

  @type kind :: :call | :macro_call | :module_dep | :behaviour | :import | :dynamic
  @type confidence :: :high | :medium | :unresolved
  @type source :: :ast | :epp | :beam | {:lsp, String.t()}

  @type t :: %__MODULE__{
          from: String.t(),
          to: String.t() | nil,
          kind: kind(),
          confidence: confidence(),
          source: source(),
          line: pos_integer() | nil,
          path: String.t() | nil
        }

  @enforce_keys [:from, :kind, :confidence, :source]
  defstruct [:from, :to, :kind, :confidence, :source, :line, :path]
end
