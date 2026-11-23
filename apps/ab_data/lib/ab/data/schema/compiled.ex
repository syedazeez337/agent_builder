defmodule AB.Data.Schema.Compiled do
  @moduledoc """
  Compiled JSON Schema Draft 2020-12 handle backed by `JSV`.

  Created by `AB.Data.Schema.compile/2` and passed to `AB.Data.Schema.validate/3`.
  Format validation policy is bound at compile time. Keep compiled handles at
  runtime (or in `:persistent_term`), not in compile-time module attributes,
  because compiled regular expressions carry OTP 28/29 runtime references.
  """

  @enforce_keys [:dialect, :root]
  defstruct [:dialect, :root, formats: true]

  @typedoc "Raw JSON Schema node (boolean or string-keyed map)."
  @type raw_schema :: boolean() | %{optional(String.t()) => term()}

  @typedoc "A compiled Draft 2020-12 schema."
  @type t :: %__MODULE__{
          dialect: String.t(),
          root: JSV.Root.t(),
          formats: boolean() | [module()]
        }
end
