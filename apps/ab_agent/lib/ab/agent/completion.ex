defmodule AB.Agent.Completion do
  @moduledoc """
  Deterministic evidence-based completion gate and adversarial self-verification
  loop for `AB.Agent.Engine` (v10-B, #173).

  Maintains a journaled artifact execution ledger tracking every created or
  modified file (via `edit_file`, `write_file`, `create_file`, or file-mutating
  shell redirections) alongside post-mutation verification evidence:

    * Deterministically rejects `:completed` when modified executable/source
      artifacts have zero post-edit execution evidence (`last_mut > last_ok_exec`),
      naming the exact unverified files.
    * Rejects `:completed` when the last tool call failed.
    * Supports an optional bounded adversarial edge-case self-audit and
      spec-contract checklist pass (`adversarial_audit: true`) for newly written
      or algorithmic/parser/sanitizer implementations.
    * Bounds retries strictly via `max_nudges` and respects remaining wall time
      so the loop always terminates cleanly.
    * Emits `[:ab, :agent, :completion_gate, :rejected | :accepted]` telemetry.
  """

  alias AB.Observe.Telemetry

  @default_max_nudges 1
  @min_remaining_ms 25_000
  @mutating_tools MapSet.new(["edit_file", "write_file", "create_file", "patch"])
  @inspection_tools MapSet.new(["read_file", "search", "list_files", "inspect"])
  @trivial_shell_re ~r/\A\s*(?:pwd|ls(?:\s+[^;&|]*)?|cat\s+[^><;&|]*|head\s+[^;&|]*|tail\s+[^;&|]*|echo\s+[^><;&|]*|which\s+[^;&|]*|whoami|env|git\s+(?:status|diff|log|branch)(?:\s+[^;&|]*)?)\s*\z/i
  @shell_write_re ~r/(?:(?:^|[;&|\s])(?:\d?>>?)\s*(?!\/dev\/null\b)([A-Za-z0-9_.\/-]*[\/.][A-Za-z0-9_.-]+)|\btee\s+(?:-a\s+)?([A-Za-z0-9_.\/-]*[\/.][A-Za-z0-9_.-]+)|\bsed\s+-i\b)/i

  @type state :: %{required(String.t()) => term()}

  @doc """
  Returns the initial persisted completion state.

  Options:
    * `:max_nudges` - maximum gate rejections before accepting (default `1`)
    * `:adversarial_audit` - when `true`, requires a spec-contract & adversarial
      edge-case audit pass after initial verification of mutated code (default `false`)
  """
  @spec initial(boolean(), keyword()) :: state()
  def initial(enabled? \\ true, opts \\ []) when is_boolean(enabled?) and is_list(opts) do
    max_nudges = max(Keyword.get(opts, :max_nudges, @default_max_nudges), 1)
    adversarial? = Keyword.get(opts, :adversarial_audit, false) == true

    %{
      "enabled" => enabled?,
      "revision" => 0,
      "last_mutation_rev" => 0,
      "last_ok_exec_rev" => 0,
      "verified_exec_count" => 0,
      "last_tool_ok" => nil,
      "modified_files" => %{},
      "adversarial_audit" => adversarial?,
      "adversarial_audited" => false,
      "max_nudges" => max_nudges,
      "nudges" => 0
    }
  end

  @doc """
  Returns the sorted list of modified file paths that have not been followed by
  a passing verification command.
  """
  @spec unverified_files(state() | nil) :: [String.t()]
  def unverified_files(nil), do: []

  def unverified_files(%{} = state) do
    last_ok_exec = state["last_ok_exec_rev"] || 0
    files = state["modified_files"] || %{}

    files
    |> Enum.filter(fn {_path, rev} -> is_integer(rev) and rev > last_ok_exec end)
    |> Enum.map(fn {path, _rev} -> path end)
    |> Enum.sort()
  end

  @doc """
  Updates the completion state after a tool execution finishes.

  Distinguishes file mutations (both file tools and shell redirections),
  read-only inspections, background launches, and real post-mutation
  verification commands.
  """
  @spec record_tool(state() | nil, String.t(), boolean(), map() | nil, integer() | nil) :: state()
  def record_tool(state, tool_name, ok?, args \\ nil, exit_code \\ nil)

  def record_tool(nil, tool_name, ok?, args, exit_code),
    do: record_tool(initial(false), tool_name, ok?, args, exit_code)

  def record_tool(%{} = state, tool_name, ok?, args, exit_code) when is_binary(tool_name) do
    rev = (state["revision"] || 0) + 1
    tool_mutating? = MapSet.member?(@mutating_tools, tool_name)
    shell_mutated_paths = extract_shell_mutated_paths(tool_name, args)
    mutating? = tool_mutating? or shell_mutated_paths != []
    inspection? = MapSet.member?(@inspection_tools, tool_name)
    bg_launch? = is_map(args) and Map.get(args, "background") == true
    job_call? = is_map(args) and is_binary(Map.get(args, "job_id"))

    job_poll? =
      job_call? and Map.get(args, "job_action") in ["status", "kill"]

    trivial_shell? =
      tool_name in ["bash", "shell"] and
        is_map(args) and
        is_binary(Map.get(args, "command")) and
        Regex.match?(@trivial_shell_re, Map.get(args, "command"))

    exit_ok? =
      if job_call? do
        exit_code == 0
      else
        is_nil(exit_code) or exit_code == 0
      end

    verified_exec? =
      not mutating? and
        not inspection? and
        not bg_launch? and
        not job_poll? and
        not trivial_shell? and
        ok? == true and
        exit_ok?

    mutated_paths =
      if ok? == true do
        (extract_tool_mutated_paths(tool_mutating?, args) ++ shell_mutated_paths)
        |> Enum.uniq()
      else
        []
      end

    next_files =
      Enum.reduce(mutated_paths, state["modified_files"] || %{}, fn path, acc ->
        Map.put(acc, path, rev)
      end)

    state
    |> Map.put("revision", rev)
    |> Map.put("last_tool_ok", ok? == true)
    |> Map.put("modified_files", next_files)
    |> then(fn s ->
      if mutating? and ok? == true do
        s
        |> Map.put("last_mutation_rev", rev)
        |> Map.put("verified_exec_count", 0)
        |> Map.put("adversarial_audited", false)
      else
        s
      end
    end)
    |> then(fn s ->
      if verified_exec? do
        s
        |> Map.put("last_ok_exec_rev", rev)
        |> Map.put("verified_exec_count", (s["verified_exec_count"] || 0) + 1)
      else
        s
      end
    end)
  end

  @doc """
  Evaluates whether a proposed final assistant response should be accepted
  or intercepted for a bounded verification or adversarial self-audit turn.

  Returns `:accept` or `{:verify, updated_state, nudge_message}`.
  """
  @spec evaluate(state() | nil, integer() | nil) :: :accept | {:verify, state(), String.t()}
  def evaluate(nil, _remaining_ms), do: :accept
  def evaluate(%{"enabled" => false}, _remaining_ms), do: :accept

  def evaluate(%{} = state, remaining_ms) do
    nudges = state["nudges"] || 0
    max_nudges = state["max_nudges"] || @default_max_nudges
    rev = state["revision"] || 0
    last_mut = state["last_mutation_rev"] || 0
    last_ok_exec = state["last_ok_exec_rev"] || 0
    verified_count = state["verified_exec_count"] || 0
    last_ok = state["last_tool_ok"]
    adversarial? = state["adversarial_audit"] == true
    audited? = state["adversarial_audited"] == true
    time_ok? = is_nil(remaining_ms) or remaining_ms >= @min_remaining_ms
    unverified = unverified_files(state)

    cond do
      nudges >= max_nudges or not time_ok? or rev == 0 ->
        emit_accepted(nudges, verified_count)
        :accept

      last_ok == false ->
        emit_rejected(:last_tool_failed, nudges + 1, length(unverified))

        {:verify, Map.put(state, "nudges", nudges + 1),
         "[completion_check: your last tool call failed. Verify the requested outcome end-to-end from the user's perspective, fix any failure, and check completeness before finishing.]"}

      last_mut > last_ok_exec ->
        emit_rejected(:unverified_mutation, nudges + 1, length(unverified))

        files_clause =
          case unverified do
            [] -> ""
            paths -> " Unverified modified files: #{Enum.join(paths, ", ")}."
          end

        {:verify, Map.put(state, "nudges", nudges + 1),
         "[completion_check: you modified files without running a fresh verification command afterward.#{files_clause} Execute and verify the modified code end-to-end from the user's perspective (exact file paths, CLI/API contract, and edge cases) without destroying required deliverables before finishing.]"}

      adversarial? and last_mut > 0 and verified_count >= 1 and not audited? ->
        emit_rejected(:adversarial_audit_required, nudges + 1, 0)

        next =
          state
          |> Map.put("nudges", nudges + 1)
          |> Map.put("adversarial_audited", true)

        {:verify, next,
         "[completion_check: before finishing, run ONE thorough adversarial self-audit against the prompt's exact contract: " <>
           "(1) re-check every explicit requirement and negative constraint (e.g. exact file paths, CLI args, formatting/clean-input preservation, live ports/services); " <>
           "(2) test minimal/default API calls (omitted optional args, positional calls) and boundary/malformed edge cases; " <>
           "(3) run an end-to-end check from a fresh client perspective and ensure all required files and background services remain intact and running.]"}

      true ->
        emit_accepted(nudges, verified_count)
        :accept
    end
  end

  defp extract_tool_mutated_paths(false, _args), do: []

  defp extract_tool_mutated_paths(true, %{"path" => p}) when is_binary(p) and p != "", do: [p]

  defp extract_tool_mutated_paths(true, %{"file_path" => p}) when is_binary(p) and p != "",
    do: [p]

  defp extract_tool_mutated_paths(true, _), do: []

  defp extract_shell_mutated_paths(tool, %{"command" => cmd})
       when tool in ["bash", "shell"] and is_binary(cmd) do
    @shell_write_re
    |> Regex.scan(cmd)
    |> Enum.flat_map(fn
      [_, p] when is_binary(p) and p != "" -> [String.trim(p, "\"'")]
      [_, "", p] when is_binary(p) and p != "" -> [String.trim(p, "\"'")]
      [_, p, _] when is_binary(p) and p != "" -> [String.trim(p, "\"'")]
      _ -> []
    end)
    |> Enum.reject(fn path ->
      path in ["&1", "&2", "/dev/null"] or Regex.match?(~r/\A\d+(?:\.\d+)?\z/, path)
    end)
  end

  defp extract_shell_mutated_paths(_, _), do: []

  defp emit_rejected(reason, attempt, unverified_count) do
    Telemetry.execute(
      [:ab, :agent, :completion, :verify_requested],
      %{attempt: attempt},
      %{reason: reason}
    )

    Telemetry.execute(
      [:ab, :agent, :completion_gate, :rejected],
      %{attempt: attempt, unverified_files: unverified_count},
      %{reason: reason}
    )
  end

  defp emit_accepted(nudges, verified_exec_count) do
    Telemetry.execute(
      [:ab, :agent, :completion_gate, :accepted],
      %{nudges: nudges, verified_exec_count: verified_exec_count},
      %{}
    )
  end
end
