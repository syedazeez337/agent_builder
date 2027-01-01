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
  @early_trigger_fraction 0.20
  @mutating_tools MapSet.new(["edit_file", "write_file", "create_file", "patch"])
  @inspection_tools MapSet.new(["read_file", "search", "list_files", "inspect"])
  @trivial_shell_re ~r/\A\s*(?:pwd|ls(?:\s+[^;&|]*)?|cat\s+[^><;&|]*|head\s+[^;&|]*|tail\s+[^;&|]*|echo\s+[^><;&|]*|which\s+[^;&|]*|whoami|env|chmod\s+[^;&|]*|chown\s+[^;&|]*|mkdir\s+[^;&|]*|cp\s+[^;&|]*|mv\s+[^;&|]*|rm\s+[^;&|]*|wc\s+[^;&|]*|stat\s+[^;&|]*|file\s+[^;&|]*|find\s+[^;&|]*|grep\s+[^;&|]*|sed\s+(?!-i)[^;&|]*|git\s+(?:status|diff|log|branch)(?:\s+[^;&|]*)?)\s*\z/i
  @shell_write_re ~r/(?:(?:^|[;&|\s])(?:\d?>>?)\s*(?!\/dev\/null\b)([A-Za-z0-9_.\/-]*[\/.][A-Za-z0-9_.-]+)|\btee\s+(?:-a\s+)?([A-Za-z0-9_.\/-]*[\/.][A-Za-z0-9_.-]+)|\bsed\s+-i\b)/i

  @type state :: %{required(String.t()) => term()}

  @doc """
  Returns the initial persisted completion state.

  Options:
    * `:max_nudges` - maximum gate rejections before accepting (default `1`)
    * `:adversarial_audit` - when `true`, requires a spec-contract & adversarial
      edge-case audit pass after initial verification of mutated code (default `false`)
    * `:mode` - `:user_recheck_early` (default; plain user-role recheck without
      automated bracketed markers plus 80% wall-time early trigger), `:user_recheck`,
      or `:automated` (legacy `[completion_check: ...]` marker)
  """
  @spec initial(boolean(), keyword()) :: state()
  def initial(enabled? \\ true, opts \\ []) when is_boolean(enabled?) and is_list(opts) do
    max_nudges = max(Keyword.get(opts, :max_nudges, @default_max_nudges), 1)
    adversarial? = Keyword.get(opts, :adversarial_audit, false) == true
    mode = normalize_mode(Keyword.get(opts, :mode, :user_recheck_early))

    %{
      "enabled" => enabled?,
      "mode" => mode,
      "early_triggered" => false,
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

  defp normalize_mode(m) when m in [:user_recheck_early, "user_recheck_early"],
    do: "user_recheck_early"

  defp normalize_mode(m) when m in [:user_recheck, "user_recheck"], do: "user_recheck"
  defp normalize_mode(m) when m in [:automated, "automated"], do: "automated"
  defp normalize_mode(_), do: "user_recheck_early"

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
    mode = state["mode"] || "user_recheck_early"
    time_ok? = is_nil(remaining_ms) or remaining_ms >= @min_remaining_ms
    unverified = unverified_files(state)

    cond do
      nudges >= max_nudges or not time_ok? or rev == 0 ->
        emit_accepted(nudges, verified_count)
        :accept

      last_ok == false ->
        emit_rejected(:last_tool_failed, nudges + 1, length(unverified))

        {:verify, Map.put(state, "nudges", nudges + 1),
         format_nudge(
           mode,
           "Your last tool call failed. Before we call this done, please double-check your work by actually running it through its real command, route, or test, fix any failure, and check completeness."
         )}

      last_mut > last_ok_exec ->
        emit_rejected(:unverified_mutation, nudges + 1, length(unverified))

        files_clause =
          case unverified do
            [] -> ""
            paths -> " Unverified modified files: #{Enum.join(paths, ", ")}."
          end

        {:verify, Map.put(state, "nudges", nudges + 1),
         format_nudge(
           mode,
           "You modified files without running a fresh verification command afterward.#{files_clause} Before we call this done, please double-check your work by actually running what you changed the way it really gets used (the command, route, or test someone would actually hit) and read the actual output and exit code. Re-reading the code and not spotting anything is not evidence. Fix anything that is wrong without destroying required deliverables."
         )}

      adversarial? and last_mut > 0 and verified_count >= 1 and not audited? ->
        emit_rejected(:adversarial_audit_required, nudges + 1, 0)

        next =
          state
          |> Map.put("nudges", nudges + 1)
          |> Map.put("adversarial_audited", true)

        {:verify, next,
         format_nudge(
           mode,
           "Before we call this done, please run one thorough adversarial self-audit against the task's exact contract by actually executing the deliverable: " <>
             "(1) re-check every explicit requirement and negative constraint (exact file paths, CLI args, formatting/clean-input preservation, live ports/services); " <>
             "(2) test minimal/default API calls (omitted optional args, positional calls) and boundary/malformed edge cases; " <>
             "(3) run an end-to-end check from a fresh client perspective and ensure all required files and background services remain intact and running."
         )}

      true ->
        emit_accepted(nudges, verified_count)
        :accept
    end
  end

  @doc """
  Evaluates the 80% wall-time early recheck trigger (`mode: :user_recheck_early`).

  Fires at most once at a turn boundary when >= 80% of `wall_ms` has elapsed and
  at least `@min_remaining_ms` remains so long-running tasks wrap up and verify
  before hitting the deadline.
  """
  @spec evaluate_early(state() | nil, integer() | nil, integer() | nil) ::
          :noop | {:verify, state(), String.t()}
  def evaluate_early(nil, _remaining_ms, _wall_ms), do: :noop
  def evaluate_early(%{"enabled" => false}, _remaining_ms, _wall_ms), do: :noop

  def evaluate_early(%{} = state, remaining_ms, wall_ms)
      when is_integer(remaining_ms) and is_integer(wall_ms) and wall_ms > 0 do
    mode = state["mode"] || "user_recheck_early"
    early_triggered? = state["early_triggered"] == true
    nudges = state["nudges"] || 0
    rev = state["revision"] || 0
    threshold_ms = trunc(wall_ms * @early_trigger_fraction)

    if mode == "user_recheck_early" and not early_triggered? and
         rev > 0 and remaining_ms <= threshold_ms and remaining_ms >= @min_remaining_ms do
      emit_rejected(:early_time_recheck, nudges, length(unverified_files(state)))

      next = Map.put(state, "early_triggered", true)

      {:verify, next,
       "Time budget is nearly exhausted (~20% remaining). Immediately write and finalize any required deliverable files, then double-check your work by actually running what you changed the way it really gets used and reading the actual output and exit code. Fix anything that is wrong and ensure required deliverables and services are intact."}
    else
      :noop
    end
  end

  def evaluate_early(_, _, _), do: :noop

  defp format_nudge("automated", body), do: "[completion_check: " <> body <> "]"
  defp format_nudge(_plain_user_mode, body), do: body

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
