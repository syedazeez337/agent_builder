defmodule AB.Agent.Critic do
  @moduledoc """
  Independent fresh-context L3 Task-First critic for `AB.Agent.Engine`.

  Runs inside a supervised, heap-bounded, time-bounded task under
  `AB.Agent.Tasks` with access to the live workspace. Evaluates the deliverable
  against the original task specification by running real probes (never mutating
  deliverables), and returns either `:approved`, `{:rejected, objection}`, or
  `:inconclusive` (fail-open so a critic timeout or crash never fails a passing
  agent run).
  """

  alias AB.Agent.Options
  alias AB.Agent.Tools.FreehandExec
  alias AB.Observe.{Clock, Telemetry}
  alias AB.Provider.{Error, Request}
  alias AB.Tools.{Context, Elish, Policy, Redact}
  alias AB.Tools.Native.{ReadFile, Search}

  @max_turns 12
  @max_format_retries 2
  @max_provider_retries 3
  @critic_max_tokens 16_384
  @retryable_errors [:rate_limited, :overloaded, :server_error, :unavailable, :transport]
  @max_heap_words 16_000_000
  @max_critic_timeout_ms 180_000
  @min_remaining_ms 45_000
  @max_tool_output_bytes 8_000
  @max_feedback_bytes 4_000
  @verdict_tool_name "submit_verdict"
  @critic_tools [FreehandExec, ReadFile, Search]

  @type review_outcome ::
          {:ok, :approved, map()}
          | {:ok, {:rejected, String.t()}, map()}
          | {:ok, :inconclusive, map()}

  @doc "Returns `true` when independent L3 review should run for `snapshot`."
  @spec should_review?(map(), integer() | nil) :: boolean()
  def should_review?(%{"independent_review" => true} = snapshot, remaining_ms) do
    rounds = snapshot["critic_rounds"] || 0
    max_rounds = snapshot["critic_max_rounds"] || 1
    rev = get_in(snapshot, ["completion", "revision"]) || 0
    time_ok? = is_nil(remaining_ms) or remaining_ms >= @min_remaining_ms
    rounds < max_rounds and rev > 0 and time_ok?
  end

  def should_review?(_, _), do: false

  @doc """
  Runs one bounded independent Task-First critic review in a fresh context.

  Never raises; returns `{:ok, :inconclusive, meta}` if the critic crashes,
  times out, or emits an unparseable verdict.
  """
  @spec review(map(), map(), integer(), String.t()) :: review_outcome()
  def review(%{} = snapshot, %{} = runtime, deadline, run_id) when is_binary(run_id) do
    started = System.monotonic_time(:millisecond)
    remaining = Clock.remaining(runtime.clock, deadline)
    budget_ms = min(@max_critic_timeout_ms, div(max(remaining, 0), 2))
    critic_model = snapshot["critic_model"] || snapshot["model"]
    critic_mode = snapshot["critic_mode"] || "task_first_changes"
    round = (snapshot["critic_rounds"] || 0) + 1

    if budget_ms < 15_000 do
      {:ok, :inconclusive,
       %{
         done: nil,
         round: round,
         duration_ms: 0,
         critic_model: critic_model,
         critic_mode: critic_mode,
         error: :insufficient_time
       }}
    else
      critic_deadline = Clock.monotonic_time(runtime.clock) + budget_ms

      task =
        Task.Supervisor.async_nolink(AB.Agent.Tasks, fn ->
          Process.flag(:max_heap_size, %{
            size: @max_heap_words,
            kill: true,
            error_logger: false
          })

          Process.set_label({:ab_agent_critic, run_id})
          run_critic_loop(snapshot, runtime, critic_deadline, run_id, critic_model, critic_mode)
        end)

      outcome =
        case Task.yield(task, budget_ms + 2_000) || Task.shutdown(task, :brutal_kill) do
          {:ok, {:ok, verdict, turns}} ->
            dur = max(System.monotonic_time(:millisecond) - started, 0)
            classify_verdict(verdict, dur, turns, round, critic_model, critic_mode)

          {:ok, {:error, reason}} ->
            dur = max(System.monotonic_time(:millisecond) - started, 0)

            {:ok, :inconclusive,
             %{
               done: nil,
               round: round,
               duration_ms: dur,
               critic_model: critic_model,
               critic_mode: critic_mode,
               error: reason
             }}

          {:exit, reason} ->
            dur = max(System.monotonic_time(:millisecond) - started, 0)

            {:ok, :inconclusive,
             %{
               done: nil,
               round: round,
               duration_ms: dur,
               critic_model: critic_model,
               critic_mode: critic_mode,
               error: {:critic_crashed, reason}
             }}

          nil ->
            dur = max(System.monotonic_time(:millisecond) - started, 0)

            {:ok, :inconclusive,
             %{
               done: nil,
               round: round,
               duration_ms: dur,
               critic_model: critic_model,
               critic_mode: critic_mode,
               error: :timeout
             }}
        end

      {:ok, _decision, meta} = outcome

      Telemetry.execute(
        [:ab, :agent, :critic, :reviewed],
        %{duration_ms: meta.duration_ms, round: meta.round},
        %{done: meta.done, critic_mode: critic_mode, critic_model: critic_model}
      )

      outcome
    end
  end

  @doc "Parses a critic JSON verdict from raw assistant text."
  @spec parse_verdict(String.t()) :: {:ok, map()} | {:error, :invalid_verdict}
  def parse_verdict(text) when is_binary(text) do
    candidates =
      [String.trim(text)] ++
        extract_all_fenced_json(text) ++
        extract_balanced_json_objects(text) ++
        [extract_outer_json_object(text)]

    Enum.find_value(candidates, {:error, :invalid_verdict}, fn
      nil ->
        nil

      "" ->
        nil

      candidate ->
        case JSON.decode(candidate) do
          {:ok, %{"done" => done} = map} when is_boolean(done) -> {:ok, map}
          _ -> nil
        end
    end)
  end

  def parse_verdict(_), do: {:error, :invalid_verdict}

  @doc "Formats a rejected critic verdict into the plain user objection message."
  @spec format_objection(map()) :: String.t()
  def format_objection(%{} = verdict) do
    feedback =
      case Map.get(verdict, "feedback") do
        s when is_binary(s) -> String.trim(s)
        _ -> ""
      end

    unmet =
      verdict
      |> Map.get("checklist", [])
      |> List.wrap()
      |> Enum.filter(fn
        %{"met" => false} -> true
        _ -> false
      end)
      |> Enum.map(fn item ->
        req = Map.get(item, "requirement", "unspecified requirement")
        ev = Map.get(item, "evidence", "not verified")
        "- #{req}: #{ev}"
      end)

    parts =
      [
        if(feedback != "", do: feedback, else: nil),
        if(unmet != [], do: Enum.join(unmet, "\n"), else: nil)
      ]
      |> Enum.reject(&is_nil/1)

    detail =
      case parts do
        [] -> "One or more task requirements were not positively verified."
        list -> Enum.join(list, "\n")
      end
      |> truncate_bytes(@max_feedback_bytes)

    "A strict verification pass determined the task is NOT yet complete.\n" <>
      "Unmet requirements / defects:\n" <>
      detail <>
      "\nAddress these, then stop again only when the task is truly complete."
  end

  defp classify_verdict(%{"done" => true}, dur, turns, round, model, mode) do
    {:ok, :approved,
     %{
       done: true,
       turns: turns,
       round: round,
       duration_ms: dur,
       critic_model: model,
       critic_mode: mode,
       feedback_bytes: 0
     }}
  end

  defp classify_verdict(%{"done" => false} = verdict, dur, turns, round, model, mode) do
    objection = format_objection(verdict)

    {:ok, {:rejected, objection},
     %{
       done: false,
       turns: turns,
       round: round,
       duration_ms: dur,
       critic_model: model,
       critic_mode: mode,
       feedback_bytes: byte_size(objection)
     }}
  end

  defp run_critic_loop(snapshot, runtime, deadline, run_id, critic_model, critic_mode) do
    with {:ok, ctx} <- build_critic_context(snapshot, runtime, run_id) do
      system_msg = {:system, critic_system_prompt(critic_mode)}
      user_msg = {:user, build_critic_user_prompt(snapshot, ctx, critic_mode)}
      tools = critic_tool_definitions()
      critic_snapshot = Map.put(snapshot, "model", critic_model)

      loop_turns(
        [system_msg, user_msg],
        tools,
        critic_snapshot,
        runtime,
        ctx,
        deadline,
        run_id,
        1,
        0
      )
    end
  end

  defp loop_turns(
         _messages,
         _tools,
         _snapshot,
         _runtime,
         _ctx,
         _deadline,
         _run_id,
         turn,
         _format_retries
       )
       when turn > @max_turns do
    {:error, :critic_turn_limit}
  end

  defp loop_turns(
         messages,
         tools,
         snapshot,
         runtime,
         ctx,
         deadline,
         run_id,
         turn,
         format_retries
       ) do
    remaining = Clock.remaining(runtime.clock, deadline)

    if remaining < 5_000 do
      {:error, :timeout}
    else
      final_turn? = turn >= @max_turns

      {turn_messages, turn_tools} =
        if final_turn? do
          {messages ++
             [
               {:user,
                "Final turn: stop running probes and call `#{@verdict_tool_name}` now (or output ONLY your JSON verdict) based on all probes you already ran."}
             ], [verdict_tool_definition()]}
        else
          {messages, tools}
        end

      request = %Request{
        model: snapshot["model"],
        messages: turn_messages,
        tools: turn_tools,
        max_tokens: @critic_max_tokens,
        reasoning_effort: :high
      }

      with {:ok, adapter, options} <-
             Options.provider(snapshot, runtime, min(remaining, 90_000), fn _ -> :ok end, run_id),
           {:ok, response} <-
             call_with_retry(adapter, request, options, runtime.clock, deadline, 0) do
        {text_parts, tool_calls} = split_response_content(response.content)

        case extract_verdict_tool_call(tool_calls) do
          {:ok, verdict} ->
            {:ok, verdict, turn}

          :none ->
            cond do
              tool_calls == [] or final_turn? ->
                final_text = Enum.join(text_parts, "\n")

                case parse_verdict(final_text) do
                  {:ok, verdict} ->
                    {:ok, verdict, turn}

                  {:error, _reason}
                  when format_retries < @max_format_retries and not final_turn? ->
                    nudge =
                      "You did not call `#{@verdict_tool_name}` or emit a valid JSON verdict. " <>
                        "Either call a probe tool to keep verifying, or call `#{@verdict_tool_name}` now with boolean `done`, `feedback`, and `checklist`."

                    next_messages =
                      if response.content != [] do
                        messages ++ [{:assistant, response.content}, {:user, nudge}]
                      else
                        messages ++ [{:user, nudge}]
                      end

                    loop_turns(
                      next_messages,
                      tools,
                      snapshot,
                      runtime,
                      ctx,
                      deadline,
                      run_id,
                      turn + 1,
                      format_retries + 1
                    )

                  {:error, reason} ->
                    {:error, reason}
                end

              true ->
                assistant_msg = {:assistant, response.content}

                tool_results =
                  Enum.map(tool_calls, fn call ->
                    output = execute_critic_tool(call, ctx, deadline)
                    {:tool_result, call.id, output}
                  end)

                loop_turns(
                  messages ++ [assistant_msg | tool_results],
                  tools,
                  snapshot,
                  runtime,
                  ctx,
                  deadline,
                  run_id,
                  turn + 1,
                  format_retries
                )
            end
        end
      end
    end
  end

  defp extract_verdict_tool_call(tool_calls) when is_list(tool_calls) do
    Enum.find_value(tool_calls, :none, fn
      %{name: @verdict_tool_name, args: %{"done" => done} = args} when is_boolean(done) ->
        {:ok, args}

      _ ->
        nil
    end)
  end

  defp call_with_retry(adapter, request, options, clock, deadline, attempt) do
    case adapter.turn(request, options) do
      {:ok, response} ->
        {:ok, response}

      {:error, %Error{type: type, retry_after_ms: retry_after}} = err
      when type in @retryable_errors and attempt < @max_provider_retries ->
        remaining = Clock.remaining(clock, deadline)
        delay_ms = min(retry_after || 1_000 * (attempt + 1), max(remaining - 5_000, 0))

        if delay_ms > 0 do
          Process.sleep(delay_ms)
          call_with_retry(adapter, request, options, clock, deadline, attempt + 1)
        else
          err
        end

      other ->
        other
    end
  end

  defp split_response_content(content) when is_list(content) do
    Enum.reduce(content, {[], []}, fn
      text, {texts, calls} when is_binary(text) ->
        {texts ++ [text], calls}

      {:text, text}, {texts, calls} when is_binary(text) ->
        {texts ++ [text], calls}

      %{"id" => id, "tool" => name, "arguments" => args}, {texts, calls} ->
        {texts, calls ++ [%{id: id, name: name, args: args}]}

      {:tool_use, id, name, args}, {texts, calls} ->
        {texts, calls ++ [%{id: id, name: name, args: args}]}

      _, acc ->
        acc
    end)
  end

  defp split_response_content(text) when is_binary(text), do: {[text], []}
  defp split_response_content(_), do: {[], []}

  defp execute_critic_tool(%{name: name, args: args}, %Context{} = ctx, deadline) do
    mod = Enum.find(@critic_tools, fn m -> m.name() == name end)

    if is_nil(mod) do
      "Tool error: unknown critic tool #{name}"
    else
      case mod.call(args || %{}, ctx, deadline) do
        {:ok, output} ->
          output
          |> format_critic_tool_output()
          |> Redact.redact_string(Options.secrets())
          |> truncate_bytes(@max_tool_output_bytes)

        {:error, reason} ->
          "Tool error: #{inspect(reason)}"
          |> Redact.redact_string(Options.secrets())
          |> truncate_bytes(@max_tool_output_bytes)
      end
    end
  rescue
    e -> "Tool error: #{Exception.message(e)}"
  end

  defp format_critic_tool_output(%{"exit_code" => code, "output" => out}) when is_binary(out),
    do: "exit_code: #{code}\n#{out}"

  defp format_critic_tool_output(%{"content" => c}) when is_binary(c), do: c
  defp format_critic_tool_output(s) when is_binary(s), do: s
  defp format_critic_tool_output(other), do: JSON.encode!(other)

  defp build_critic_context(snapshot, runtime, run_id) do
    worktree = snapshot["worktree"]
    tool_names = Enum.map(@critic_tools, & &1.name())

    with {:ok, role} <-
           Policy.role(:worker,
             allowed_tools: tool_names,
             allowed_effects: [:read, :shell],
             path_scopes: [worktree, System.tmp_dir!()]
           ),
         {:ok, actor} <- Policy.new_actor(run_id, role) do
      Context.new(
        run_id: run_id,
        actor: actor,
        worktree: worktree,
        clock: runtime.clock,
        metadata: %{shell_backend: :elish}
      )
    end
  end

  defp critic_tool_definitions do
    Enum.map(@critic_tools, fn mod ->
      %{
        "name" => mod.name(),
        "description" => mod.description(),
        "input_schema" => mod.input_schema()
      }
    end) ++ [verdict_tool_definition()]
  end

  defp verdict_tool_definition do
    %{
      "name" => @verdict_tool_name,
      "description" =>
        "Submit your final verification verdict after running real probes against every core requirement.",
      "input_schema" => %{
        "type" => "object",
        "required" => ["done", "feedback", "checklist"],
        "additionalProperties" => false,
        "properties" => %{
          "done" => %{"type" => "boolean"},
          "feedback" => %{"type" => "string"},
          "checklist" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["requirement", "met", "evidence"],
              "additionalProperties" => false,
              "properties" => %{
                "requirement" => %{"type" => "string"},
                "met" => %{"type" => "boolean"},
                "evidence" => %{"type" => "string"}
              }
            }
          }
        }
      }
    }
  end

  defp critic_system_prompt(mode) do
    opening =
      if mode == "task_first_trajectory" do
        "You are a CRITIC auditing an agent's completed work independently and skeptically. " <>
          "The agent's task and recent session summary are provided. Do NOT trust its reasoning or that its commands passed; " <>
          "the decisive failure is usually NOT visible in what the agent already ran. Form your OWN judgment by RUNNING the real deliverable."
      else
        "You are a CRITIC auditing an agent's completed work independently and skeptically against the task spec alone. " <>
          "You are given the task, changed files, and live workspace access. " <>
          "The decisive failure is usually NOT visible in what the agent already ran or in a clean read of the diff. Form your OWN judgment by RUNNING the real deliverable."
      end

    opening <>
      "\n\nWork in THREE steps:\n" <>
      "1. CHECKLIST: enumerate the task's real requirements as a WEIGHTED list (3=core, 2=important, 1=nice-to-have), covering EVERY one. " <>
      "Name the deep correctness property the task hinges on (where a passing-looking solution could still be wrong) and put a weight-3 item there.\n" <>
      "2. VERIFY BY RUNNING (observation, not reading): for EACH item, probe the ACTUAL deliverable and ground your claim ONLY in output you observe. " <>
      "Run it through the real surface its user/test hits (command, route, CLI, or API), test alternative/minimal/default argument conventions, " <>
      "check exact artifact paths, test clean-input preservation AND adversarial edge cases, and recompute expected answers independently from the spec. " <>
      "You may write and run throwaway probes under /tmp (never in the workspace). A clean read settles nothing.\n" <>
      "3. VERDICT: judge strictly ONLY from evidence you observed. `done`=true ONLY when probes you ran positively demonstrate every core requirement holds. " <>
      "NEVER MUTATE THE DELIVERABLE: do not modify, delete, overwrite, or reset workspace files; throwaway probes go in /tmp.\n\n" <>
      "When you have probed EVERY requirement, call the `#{@verdict_tool_name}` tool with your final verdict (`done`, `feedback`, and `checklist`)."
  end

  defp build_critic_user_prompt(snapshot, ctx, mode) do
    task = extract_original_task(snapshot)

    modified =
      snapshot
      |> get_in(["completion", "modified_files"])
      |> Kernel.||(%{})
      |> Map.keys()
      |> Enum.sort()

    git_summary = collect_git_summary(snapshot["worktree"], ctx)

    base =
      "TASK SPECIFICATION:\n#{task}\n\n" <>
        "MODIFIED FILES RECORDED:\n#{if modified == [], do: "(none recorded)", else: Enum.join(modified, "\n")}\n\n" <>
        "WORKSPACE DIFF SUMMARY:\n#{git_summary}"

    if mode == "task_first_trajectory" do
      base <> "\n\nAGENT SESSION SUMMARY:\n" <> summarize_trajectory(snapshot)
    else
      base
    end
  end

  defp extract_original_task(%{"base" => base}) when is_list(base) do
    base
    |> Enum.reverse()
    |> Enum.find_value("(task unavailable)", fn
      ["user", text] when is_binary(text) -> text
      _ -> nil
    end)
  end

  defp extract_original_task(_), do: "(task unavailable)"

  defp collect_git_summary(worktree, ctx) do
    case Elish.run("git status --short && git diff --stat", worktree, ctx, timeout_ms: 5_000) do
      {:ok, %{"output" => out}} when is_binary(out) and out != "" ->
        truncate_bytes(out, 2_000)

      _ ->
        "(not a git repository or no diff)"
    end
  rescue
    _ -> "(diff unavailable)"
  end

  defp summarize_trajectory(%{"groups" => groups}) when is_list(groups) do
    groups
    |> Enum.take(-10)
    |> Enum.flat_map(fn group ->
      Enum.map(group, fn
        ["assistant", items] when is_list(items) ->
          text =
            items
            |> Enum.filter(&is_binary/1)
            |> Enum.join(" ")
            |> truncate_bytes(300)

          if text != "", do: "ASSISTANT: #{text}", else: nil

        ["tool_result", _id, text] when is_binary(text) ->
          "TOOL: " <> truncate_bytes(text, 250)

        _ ->
          nil
      end)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
    |> truncate_bytes(3_000)
  end

  defp summarize_trajectory(_), do: "(no trajectory)"

  defp extract_all_fenced_json(text) do
    ~r/```(?:json)?\s*(\{.*?\})\s*```/s
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reverse()
  end

  defp extract_balanced_json_objects(text) do
    len = byte_size(text)

    if len < 2 do
      []
    else
      collect_balanced_objects(text, 0, len, [])
      |> Enum.reverse()
    end
  end

  defp collect_balanced_objects(_bin, idx, len, acc) when idx >= len, do: acc

  defp collect_balanced_objects(bin, idx, len, acc) do
    if :binary.at(bin, idx) == ?{ do
      case scan_balanced_object(bin, idx + 1, len, 1, false, false) do
        {:ok, end_idx} ->
          obj = binary_part(bin, idx, end_idx - idx + 1)
          collect_balanced_objects(bin, end_idx + 1, len, [obj | acc])

        :incomplete ->
          collect_balanced_objects(bin, idx + 1, len, acc)
      end
    else
      collect_balanced_objects(bin, idx + 1, len, acc)
    end
  end

  defp scan_balanced_object(_bin, idx, len, _depth, _in_str, _esc) when idx >= len,
    do: :incomplete

  defp scan_balanced_object(bin, idx, len, depth, true, true),
    do: scan_balanced_object(bin, idx + 1, len, depth, true, false)

  defp scan_balanced_object(bin, idx, len, depth, true, false) do
    case :binary.at(bin, idx) do
      ?\\ -> scan_balanced_object(bin, idx + 1, len, depth, true, true)
      ?" -> scan_balanced_object(bin, idx + 1, len, depth, false, false)
      _ -> scan_balanced_object(bin, idx + 1, len, depth, true, false)
    end
  end

  defp scan_balanced_object(bin, idx, len, depth, false, _esc) do
    case :binary.at(bin, idx) do
      ?" -> scan_balanced_object(bin, idx + 1, len, depth, true, false)
      ?{ -> scan_balanced_object(bin, idx + 1, len, depth + 1, false, false)
      ?} when depth == 1 -> {:ok, idx}
      ?} -> scan_balanced_object(bin, idx + 1, len, depth - 1, false, false)
      _ -> scan_balanced_object(bin, idx + 1, len, depth, false, false)
    end
  end

  defp extract_outer_json_object(text) do
    case {:binary.match(text, "{"), find_last_byte(text, ?})} do
      {{start, 1}, last} when is_integer(last) and last > start ->
        binary_part(text, start, last - start + 1)

      _ ->
        nil
    end
  end

  defp find_last_byte(bin, byte) do
    do_find_last_byte(bin, byte_size(bin) - 1, byte)
  end

  defp do_find_last_byte(_bin, idx, _byte) when idx < 0, do: nil

  defp do_find_last_byte(bin, idx, byte) do
    if :binary.at(bin, idx) == byte, do: idx, else: do_find_last_byte(bin, idx - 1, byte)
  end

  defp truncate_bytes(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate_bytes(text, max_bytes) do
    text
    |> String.slice(0, max_bytes)
    |> then(&(&1 <> "...[truncated]"))
  end
end
