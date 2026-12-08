defmodule AB.Agent.PrefixCache do
  @moduledoc """
  Prompt prefix-cache stability invariants for `ab_agent` (#122).

  Verifies that turn N+1's serialized prefix (system prompt, tool schemas, and
  prior messages) is byte-identical to turn N's prefix before compaction, so
  LLM providers consistently hit input token caches.
  """

  alias AB.Data.Hash

  @doc "Computes a canonical SHA-256 digest of a prompt prefix `{system, tools, messages}`."
  @spec prefix_digest(String.t(), list(), list()) :: String.t()
  def prefix_digest(system_prompt, tools, messages)
      when is_binary(system_prompt) and is_list(tools) and is_list(messages) do
    payload =
      JSON.encode!(%{
        "system" => system_prompt,
        "tools" => tools,
        "messages" => messages
      })

    "sha256:" <> Hash.sha256(payload)
  end

  @doc """
  Returns `true` when `next_messages` strictly appends to `prev_messages`
  without mutating any earlier message in the prefix.
  """
  @spec prefix_stable?(String.t(), list(), list(), String.t(), list(), list()) :: boolean()
  def prefix_stable?(sys1, tools1, prev_msgs, sys2, tools2, next_msgs)
      when is_binary(sys1) and is_binary(sys2) and is_list(tools1) and is_list(tools2) and
             is_list(prev_msgs) and is_list(next_msgs) do
    if length(next_msgs) < length(prev_msgs) do
      false
    else
      shared_next = Enum.take(next_msgs, length(prev_msgs))
      prefix_digest(sys1, tools1, prev_msgs) == prefix_digest(sys2, tools2, shared_next)
    end
  end
end
