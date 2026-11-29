defmodule AB.Provider.Request do
  @moduledoc "Model selection, conversation, tool definitions and output budget."

  @enforce_keys [:model, :messages, :max_tokens]
  defstruct [:model, :messages, :max_tokens, :reasoning_effort, tools: []]

  @type t :: %__MODULE__{
          model: String.t(),
          messages: [AB.Provider.message()],
          tools: [AB.Provider.tool_definition()],
          max_tokens: pos_integer(),
          reasoning_effort: AB.Provider.reasoning_effort() | nil
        }
end
