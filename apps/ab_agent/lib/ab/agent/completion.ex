defmodule AB.Agent.Completion do
  @moduledoc """
  Evidence-based completion gate for `AB.Agent.Engine`.

  Tracks bounded, journaled execution state (workspace mutations, last tool
  outcome, and verification nudges) so the engine does not accept premature
  completion after a failed tool call or unverified file edit while always
  respecting deadlines and bounding retries.
  """

  alias AB.Observe.Telemetry

  @max_nudges 1
  @min_remaining_ms 25_000
  @mutating_tools MapSet.new(["edit_file", "write_file", "create_file"])

  @type state :: %{required(String.t()) => term()}

  @doc "Returns the initial persisted completion state."
  @spec initial(boolean()) :: state()
  def initial(enabled? \\ true) when is_boolean(enabled?) do
    %{
      "enabled" => enabled?,
      "revision" => 0,
      "last_mutation_rev" => 0,
      "last_ok_exec_rev" => 0,
      "last_tool_ok" => nil,
      "nudges" => 0
    }
  end

  @doc """
  Updates the completion state after a tool execution finishes.
  """
  @spec record_tool(state() | nil, String.t(), boolean()) :: state()
  def record_tool(nil, tool_name, ok?), do: record_tool(initial(false), tool_name, ok?)

  def record_tool(%{} = state, tool_name, ok?) when is_binary(tool_name) do
    rev = (state["revision"] || 0) + 1
    mutating? = MapSet.member?(@mutating_tools, tool_name)

    state
    |> Map.put("revision", rev)
    |> Map.put("last_tool_ok", ok? == true)
    |> then(fn s ->
      if mutating?, do: Map.put(s, "last_mutation_rev", rev), else: s
    end)
    |> then(fn s ->
      if not mutating? and ok? == true, do: Map.put(s, "last_ok_exec_rev", rev), else: s
    end)
  end

  @doc """
  Evaluates whether a proposed final assistant response should be accepted
  or intercepted for one bounded verification turn.

  Returns `:accept` or `{:verify, updated_state, nudge_message}`.
  """
  @spec evaluate(state() | nil, integer() | nil) :: :accept | {:verify, state(), String.t()}
  def evaluate(nil, _remaining_ms), do: :accept
  def evaluate(%{"enabled" => false}, _remaining_ms), do: :accept

  def evaluate(%{} = state, remaining_ms) do
    nudges = state["nudges"] || 0
    rev = state["revision"] || 0
    last_mut = state["last_mutation_rev"] || 0
    last_ok_exec = state["last_ok_exec_rev"] || 0
    last_ok = state["last_tool_ok"]
    time_ok? = is_nil(remaining_ms) or remaining_ms >= @min_remaining_ms

    cond do
      nudges >= @max_nudges or not time_ok? or rev == 0 ->
        :accept

      last_ok == false ->
        emit_nudge(:last_tool_failed, nudges + 1)

        {:verify, Map.put(state, "nudges", nudges + 1),
         "[completion_check: your last tool call failed. Verify the requested outcome end-to-end from the user's perspective, fix any failure, and check completeness before finishing.]"}

      last_mut > last_ok_exec ->
        emit_nudge(:unverified_mutation, nudges + 1)

        {:verify, Map.put(state, "nudges", nudges + 1),
         "[completion_check: you modified files without running a fresh verification command afterward. Test the requested outcome end-to-end from the user's perspective (and check completeness if multiple results are required) before finishing.]"}

      true ->
        :accept
    end
  end

  defp emit_nudge(reason, attempt) do
    Telemetry.execute(
      [:ab, :agent, :completion, :verify_requested],
      %{attempt: attempt},
      %{reason: reason}
    )
  end
end
