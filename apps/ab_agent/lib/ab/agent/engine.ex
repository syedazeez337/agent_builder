defmodule AB.Agent.Engine do
  @moduledoc false

  alias AB.Agent.{Cascade, Completion, Critic, Observation, Options, Result, Store}
  alias AB.Observe.Clock
  alias AB.Provider.{Error, Request, Usage}
  alias AB.Tools.{Context, Policy, Redact, Registry, Untrusted}

  @native_tools [
    AB.Tools.Native.ReadFile,
    AB.Tools.Native.Search,
    AB.Tools.Native.EditFile,
    AB.Tools.Native.CreateFile,
    AB.Agent.Tools.FreehandExec,
    AB.Agent.Tools.Write,
    AB.Agent.Tools.List
  ]
  @flagship_native_tools [
    AB.Tools.Native.ReadFile,
    AB.Tools.Native.Search,
    AB.Tools.Native.EditFile,
    AB.Tools.Native.CreateFile,
    AB.Agent.Tools.FreehandExec
  ]
  @docker_native_tools [
    AB.Agent.Tools.DockerNative.ReadFile,
    AB.Agent.Tools.DockerNative.Search,
    AB.Agent.Tools.DockerNative.EditFile,
    AB.Agent.Tools.DockerNative.CreateFile,
    AB.Agent.Tools.DockerNative.Shell,
    AB.Agent.Tools.DockerNative.Write,
    AB.Agent.Tools.DockerNative.List
  ]
  @freehand_tools [
    AB.Agent.Tools.FreehandExec
  ]
  @read_only_tool_names MapSet.new(["read_file", "search", "list_files"])
  @max_parallel_reads 8
  @max_incomplete_retries 2
  @default_max_model_retries 4
  @retryable_model_errors [
    :timeout_unknown_outcome,
    :rate_limited,
    :overloaded,
    :transport,
    :server_error,
    :unavailable
  ]
  @dispatch_max_output_bytes 512 * 1024
  @max_transcript_bytes 2 * 1024 * 1024
  @reasons %{
    completed: {:completed, "The model finished."},
    cancelled: {:cancelled, "The operator cancelled the run."},
    deadline: {:blocked, "The wall-clock budget expired."},
    turn_budget: {:blocked, "The model turn budget was exhausted."},
    token_budget: {:blocked, "The token budget was exhausted."},
    cost_budget: {:blocked, "The cost budget was exhausted."},
    cost_unavailable: {:blocked, "The provider did not report a priced usage total."},
    model_outcome_unknown: {:unknown, "A model turn is on operator hold."},
    tool_outcome_unknown: {:unknown, "A tool call is on operator hold."},
    provider_failed: {:failed, "The model provider rejected or failed the request."},
    provider_unavailable: {:blocked, "The model provider is unavailable."},
    incomplete_turn: {:failed, "The model stopped before completing its response."},
    context_too_large: {:blocked, "The model response exceeded the retained context limit."},
    compaction_failed: {:failed, "The model did not return a usable summary."},
    journal_unavailable: {:failed, "Run state could not be saved or recovered."}
  }
  @reason_names Map.new(@reasons, fn {key, _} -> {Atom.to_string(key), key} end)

  def boot(root, id, initial) do
    with {:ok, store} <- Store.open(root, id, not is_nil(initial)) do
      result =
        with {:ok, _} <- Store.sync(store),
             {:ok, projection} <- Store.projection(store),
             {:ok, snapshot} <- Store.snapshot(store, projection) do
          restore_or_initialize(store, projection, snapshot, initial)
        end

      case result do
        {:ok, _, _, _} ->
          result

        {:error, _} ->
          Store.close_after_failed_boot(store, not is_nil(initial))
          result
      end
    end
  end

  defp restore_or_initialize(_store, _, nil, nil), do: {:error, :run_not_initialized}

  defp restore_or_initialize(store, _, nil, initial), do: save(store, initial)

  defp restore_or_initialize(store, projection, snapshot, _) do
    restore(store, snapshot, projection, false)
  end

  def restore(store, snapshot, projection, cancelled?) do
    with {:ok, projection} <- reconcile(store, projection) do
      recovered = apply_tail(snapshot, projection, cancelled?)

      updated =
        if cancelled? and is_nil(recovered["result"]),
          do: finish(recovered, :cancelled),
          else: recovered

      if updated == snapshot do
        {:ok, store, snapshot, projection.seq}
      else
        save(store, updated)
      end
    end
  end

  defp reconcile(store, %{intent: intent, outcome: nil, seq: seq}) when not is_nil(intent) do
    with :ok <- Store.hold_pending(store),
         {:ok, %{outcome: outcome} = projection} <- Store.projection(store, seq),
         true <- not is_nil(outcome) do
      {:ok, projection}
    else
      false -> {:error, :missing_effect_outcome}
      error -> error
    end
  end

  defp reconcile(_, projection), do: {:ok, projection}

  defp apply_tail(snapshot, %{intent: nil}, _cancelled?), do: snapshot

  defp apply_tail(
         snapshot,
         %{intent: %{operation: operation}, outcome: %{status: :ambiguous}},
         cancelled?
       )
       when operation in ["model_turn", "model_compaction"] do
    max_retries = max_model_retries(snapshot)
    max_total = max(max_retries * 3, 15)
    consecutive = (snapshot["model_retries"] || 0) + 1
    total = (snapshot["total_model_retries"] || 0) + 1

    # Operator cancel during an active model call always preserves the hold.
    # Unplanned crash recovery retries if within bounded retry budget.
    if not cancelled? and consecutive <= max_retries and total <= max_total do
      snapshot
      |> Map.put("model_retries", consecutive)
      |> Map.put("total_model_retries", total)
    else
      snapshot |> Map.update!("turns", &(&1 + 1)) |> finish(:model_outcome_unknown)
    end
  end

  defp apply_tail(snapshot, %{outcome: %{status: :ambiguous}}, _cancelled?),
    do: finish(snapshot, :tool_outcome_unknown)

  defp apply_tail(snapshot, %{outcome: outcome}, _cancelled?),
    do: add_tool_result(snapshot, tool_text(outcome))

  def step(store, snapshot, seq, runtime, deadline) do
    cond do
      snapshot["result"] ->
        {:ok, store, snapshot, seq}

      Clock.remaining(runtime.clock, deadline) == 0 ->
        save(store, finish(snapshot, :deadline))

      reason = exhaustion(snapshot) ->
        save(store, finish(snapshot, reason))

      snapshot["pending"] != [] ->
        run_tool(store, snapshot, seq, runtime, deadline)

      compact?(snapshot) ->
        case prune_old_tool_outputs(snapshot) do
          {:pruned, pruned_snapshot, reclaimed} ->
            emit(runtime, {:context_pruned, %{reclaimed_tokens: reclaimed}})

            with {:ok, store, pruned_snapshot, _next_seq} <- save(store, pruned_snapshot) do
              if compact?(pruned_snapshot) do
                model(store, pruned_snapshot, runtime, deadline, :compact)
              else
                model(store, pruned_snapshot, runtime, deadline, :turn)
              end
            end

          :unchanged ->
            model(store, snapshot, runtime, deadline, :compact)
        end

      true ->
        case maybe_early_recheck(snapshot, runtime) do
          {:verify, updated_snapshot, meta} ->
            emit(runtime, {:completion_gate, meta})

            with {:ok, store, saved, _next_seq} <- save(store, updated_snapshot) do
              model(store, saved, runtime, deadline, :turn)
            end

          :noop ->
            model(store, snapshot, runtime, deadline, :turn)
        end
    end
  end

  def stop(store, reason) do
    with {:ok, _} <- Store.sync(store),
         {:ok, projection} <- Store.projection(store),
         {:ok, snapshot} when not is_nil(snapshot) <- Store.snapshot(store, projection),
         {:ok, _, snapshot, seq} <- restore(store, snapshot, projection, reason == :cancelled) do
      if snapshot["result"],
        do: {:ok, store, snapshot, seq},
        else: save(store, finish(snapshot, reason))
    else
      {:ok, nil} -> {:error, :run_not_initialized}
      error -> error
    end
  end

  def status(%{"result" => nil, "turns" => turns} = snapshot),
    do: %{status: :running, turns: turns, target: snapshot["target"]}

  def status(snapshot) do
    reason = Map.fetch!(@reason_names, snapshot["result"])
    result(snapshot, reason)
  end

  def result(snapshot, reason) do
    {status, base_report} = Map.fetch!(@reasons, reason)

    report =
      case snapshot["hold_detail"] do
        detail when is_binary(detail) and detail != "" and reason == :tool_outcome_unknown ->
          base_report <> " (" <> detail <> ")"

        _ ->
          base_report
      end

    %Result{
      status: status,
      reason: reason,
      report: report,
      turns: snapshot["turns"] || 0,
      tokens: snapshot["tokens"] || 0,
      input_tokens: snapshot["input_tokens"] || 0,
      uncached_input_tokens: snapshot["uncached_input_tokens"] || 0,
      output_tokens: snapshot["output_tokens"] || 0,
      cache_read_tokens: snapshot["cache_read_tokens"] || 0,
      cache_write_tokens: snapshot["cache_write_tokens"] || 0,
      cost_nano_usd: snapshot["cost"],
      target: snapshot["target"]
    }
  end

  defp finish(snapshot, reason), do: Map.put(snapshot, "result", Atom.to_string(reason))

  defp save(store, snapshot) do
    with {:ok, seq} <- Store.checkpoint(store, snapshot), do: {:ok, store, snapshot, seq}
  end

  defp model(store, snapshot, runtime, deadline, kind) do
    snapshot = maybe_reload_transcript(store, snapshot)
    operation = if kind == :compact, do: "model_compaction", else: "model_turn"

    with {:ok, context} <- context(store, snapshot, runtime),
         {:ok, tools} <-
           if(kind == :turn,
             do: definitions(:turn, context, snapshot["mode"], snapshot["tool_preset"]),
             else: definitions(kind, context)
           ),
         {:ok, intent, seq} <- Store.intent(store, operation) do
      turn_timeout = snapshot["limits"]["turn_timeout_ms"] || 180_000
      timeout = min(turn_timeout, Clock.remaining(runtime.clock, deadline))

      if timeout == 0 do
        record_model(store, intent, :failed, finish(snapshot, :deadline))
      else
        {reasoning_effort, effort_trigger} = Cascade.route(snapshot, kind)
        max_output = Cascade.max_output_tokens(snapshot, reasoning_effort)

        request = %Request{
          model: snapshot["model"],
          messages: messages(snapshot, kind),
          tools: tools,
          max_tokens:
            case snapshot["limits"]["max_tokens"] do
              cap when is_integer(cap) -> min(max_output, max(cap - snapshot["tokens"], 1))
              _ -> max_output
            end,
          reasoning_effort: reasoning_effort
        }

        emit(
          runtime,
          {:model_started,
           %{
             turn: (snapshot["turns"] || 0) + 1,
             kind: kind,
             reasoning_effort: reasoning_effort,
             effort_trigger: effort_trigger
           }}
        )

        model_started_ms = System.monotonic_time(:millisecond)
        Process.delete(:ab_first_delta_ms)

        outcome =
          with {:ok, adapter, options} <-
                 Options.provider(
                   snapshot,
                   runtime,
                   timeout,
                   event_callback(runtime),
                   store.run.id
                 ) do
            adapter.turn(request, options)
          end

        model_ms = max(System.monotonic_time(:millisecond) - model_started_ms, 0)

        ttft_ms =
          case Process.delete(:ab_first_delta_ms) do
            first when is_integer(first) -> max(first - model_started_ms, 0)
            _ -> nil
          end

        handle_model_outcome(
          outcome,
          request,
          store,
          snapshot,
          {intent, seq},
          runtime,
          kind,
          deadline,
          %{
            model_ms: model_ms,
            ttft_ms: ttft_ms,
            reasoning_effort: reasoning_effort,
            effort_trigger: effort_trigger
          }
        )
      end
    end
  end

  defp handle_model_outcome(
         {:ok, response},
         request,
         store,
         snapshot,
         {intent, _},
         runtime,
         kind,
         deadline,
         timing
       ) do
    secrets = Options.secrets()

    target =
      if response.target, do: Redact.redact_string(Atom.to_string(response.target), secrets)

    updated =
      snapshot
      |> Map.put("model_retries", 0)
      |> account(response, request)
      |> Map.put("target", target)
      |> apply_response(response, secrets, kind, runtime, deadline, store.run.id)
      |> maybe_write_transcript(store)

    journal_started_ms = System.monotonic_time(:millisecond)

    with {:ok, _, _, _} = checkpoint <- record_model(store, intent, :succeeded, updated, target) do
      journal_ms = max(System.monotonic_time(:millisecond) - journal_started_ms, 0)
      emit(runtime, {:model_finished, target})

      emit_turn_usage(
        runtime,
        updated["turns"],
        response,
        Map.put(timing, :journal_ms, journal_ms)
      )

      checkpoint
    end
  end

  defp handle_model_outcome(
         {:error, %Error{type: type} = error},
         _request,
         store,
         snapshot,
         {intent, seq},
         runtime,
         _kind,
         deadline,
         _timing
       )
       when type in @retryable_model_errors do
    max_retries = max_model_retries(snapshot)
    max_total = max(max_retries * 3, 15)
    consecutive = (snapshot["model_retries"] || 0) + 1
    total = (snapshot["total_model_retries"] || 0) + 1
    remaining = Clock.remaining(runtime.clock, deadline)
    outcome_status = if type == :timeout_unknown_outcome, do: :ambiguous, else: :failed

    if consecutive <= max_retries and total <= max_total and remaining > 2_000 do
      delay_ms = retry_backoff_ms(consecutive, error.retry_after_ms, remaining)

      updated =
        snapshot
        |> Map.put("model_retries", consecutive)
        |> Map.put("total_model_retries", total)

      extra = %{
        "retryable" => true,
        "error_type" => Atom.to_string(type),
        "attempt" => consecutive
      }

      with {:ok, next_seq} <-
             Store.outcome(store, intent, outcome_status, updated, nil, extra) do
        :telemetry.execute(
          [:ab, :agent, :model_retry],
          %{attempt: consecutive, total_attempts: total, delay_ms: delay_ms},
          %{run_id: store.run.id, reason: type, target: snapshot["target"]}
        )

        {:retry_after, delay_ms, store, updated, next_seq}
      end
    else
      if type == :timeout_unknown_outcome do
        with {:ok, _} <- Store.outcome(store, intent, :ambiguous, nil),
             {:ok, projection} <- Store.projection(store, seq) do
          restore(store, snapshot, projection, true)
        end
      else
        updated = snapshot |> Map.update!("turns", &(&1 + 1)) |> finish(:provider_unavailable)
        record_model(store, intent, :failed, updated)
      end
    end
  end

  defp handle_model_outcome(
         {:error, %Error{type: _type}},
         _,
         store,
         snapshot,
         {intent, _},
         _,
         _,
         _,
         _
       ) do
    updated = snapshot |> Map.update!("turns", &(&1 + 1)) |> finish(:provider_failed)
    record_model(store, intent, :failed, updated)
  end

  defp max_model_retries(snapshot) do
    case get_in(snapshot, ["limits", "max_model_retries"]) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_max_model_retries
    end
  end

  defp retry_backoff_ms(attempt, retry_after_ms, remaining_ms) do
    base_ms = min(30_000, 1_000 * Integer.pow(2, min(attempt - 1, 5)))

    raw_delay =
      if is_integer(retry_after_ms) and retry_after_ms > 0 do
        retry_after_ms
      else
        :rand.uniform(base_ms)
      end

    min(raw_delay, max(remaining_ms - 1_000, 100))
  end

  defp record_model(store, intent, status, snapshot, target \\ nil) do
    with {:ok, seq} <- Store.outcome(store, intent, status, snapshot, target),
         do: {:ok, store, snapshot, seq}
  end

  defp account(snapshot, response, request) do
    {tokens, cost, total_in, uncached_in, out_tok, cache_read, cache_write} =
      case response.usage do
        %Usage{} = usage ->
          uncached = max(usage.input_tokens || 0, 0)
          out = max(usage.output_tokens || 0, 0)
          c_read = max(usage.cache_read_tokens || 0, 0)
          c_write = max(usage.cache_write_tokens || 0, 0)
          total = uncached + out + c_read + c_write

          {total, usage_cost_nano_usd(usage), uncached + c_read + c_write, uncached, out, c_read,
           c_write}

        nil ->
          {estimate([wire(request.messages), response.content]), nil, 0, 0, 0, 0, 0}
      end

    snapshot
    |> Map.update!("turns", &(&1 + 1))
    |> Map.update!("tokens", &(&1 + tokens))
    |> Map.update("input_tokens", total_in, &(&1 + total_in))
    |> Map.update("uncached_input_tokens", uncached_in, &(&1 + uncached_in))
    |> Map.update("output_tokens", out_tok, &(&1 + out_tok))
    |> Map.update("cache_read_tokens", cache_read, &(&1 + cache_read))
    |> Map.update("cache_write_tokens", cache_write, &(&1 + cache_write))
    |> Map.update!("cost", fn total ->
      if is_integer(total) and is_integer(cost), do: total + cost
    end)
  end

  defp apply_response(snapshot, response, secrets, kind, runtime, deadline, run_id) do
    content = Redact.redact(response.content, secrets)
    stop = response.stop_reason
    calls = Enum.filter(content, &(is_map(&1) and Map.has_key?(&1, "tool")))

    cond do
      snapshot["limits"]["max_cost_nano_usd"] && is_nil(snapshot["cost"]) ->
        finish(snapshot, :cost_unavailable)

      is_integer(snapshot["limits"]["max_tokens"]) and
          snapshot["tokens"] > snapshot["limits"]["max_tokens"] ->
        finish(snapshot, :token_budget)

      snapshot["limits"]["max_cost_nano_usd"] &&
          snapshot["cost"] > snapshot["limits"]["max_cost_nano_usd"] ->
        finish(snapshot, :cost_budget)

      estimate(content) > response_token_limit(snapshot) ->
        finish(snapshot, :context_too_large)

      kind == :compact ->
        apply_summary(snapshot, stop, content)

      stop in [:tool_use, :end_turn, :stop_sequence] and calls != [] and length(calls) <= 16 ->
        snapshot
        |> Map.put("incomplete_retries", 0)
        |> Map.update!("groups", &(&1 ++ [[["assistant", content]]]))
        |> Map.put("pending", calls)

      stop in [:end_turn, :stop_sequence] and calls == [] and non_empty_content?(content) ->
        remaining_ms = remaining_wall_ms(snapshot, runtime.clock)
        comp_mode = get_in(snapshot, ["completion", "mode"]) || "user_recheck_early"

        case Completion.evaluate(snapshot["completion"], remaining_ms) do
          {:verify, updated_completion, nudge} ->
            emit(
              runtime,
              {:completion_gate,
               %{
                 decision: :rejected,
                 attempt: updated_completion["nudges"],
                 mode: comp_mode
               }}
            )

            snapshot
            |> Map.put("incomplete_retries", 0)
            |> Map.put("completion", updated_completion)
            |> Map.update!("groups", &(&1 ++ [[["assistant", content], ["user", nudge]]]))

          :accept ->
            emit(
              runtime,
              {:completion_gate,
               %{
                 decision: :accepted,
                 attempt: get_in(snapshot, ["completion", "nudges"]) || 0,
                 mode: comp_mode
               }}
            )

            maybe_run_critic(snapshot, content, runtime, deadline, run_id, remaining_ms)
        end

      true ->
        recover_incomplete_turn(snapshot, stop, content, calls)
    end
  end

  defp maybe_run_critic(snapshot, content, runtime, deadline, run_id, remaining_ms) do
    if Critic.should_review?(snapshot, remaining_ms) do
      {:ok, decision, meta} = Critic.review(snapshot, runtime, deadline, run_id)
      emit(runtime, {:critic_review, meta})
      next_rounds = (snapshot["critic_rounds"] || 0) + 1

      case decision do
        {:rejected, objection} ->
          snapshot
          |> Map.put("incomplete_retries", 0)
          |> Map.put("critic_rounds", next_rounds)
          |> Map.update!("groups", &(&1 ++ [[["assistant", content], ["user", objection]]]))

        _ ->
          snapshot
          |> Map.put("incomplete_retries", 0)
          |> Map.put("critic_rounds", next_rounds)
          |> Map.update!("groups", &(&1 ++ [[["assistant", content]]]))
          |> finish(:completed)
      end
    else
      snapshot
      |> Map.put("incomplete_retries", 0)
      |> Map.update!("groups", &(&1 ++ [[["assistant", content]]]))
      |> finish(:completed)
    end
  end

  defp maybe_early_recheck(snapshot, runtime) do
    remaining_ms = remaining_wall_ms(snapshot, runtime.clock)
    wall_ms = get_in(snapshot, ["limits", "wall_ms"])

    case Completion.evaluate_early(snapshot["completion"], remaining_ms, wall_ms) do
      {:verify, updated_completion, prompt} ->
        updated =
          snapshot
          |> Map.put("completion", updated_completion)
          |> Map.update!("groups", &(&1 ++ [[["user", prompt]]]))

        {:verify, updated,
         %{
           decision: :early_recheck,
           reason: :early_time_recheck,
           attempt: updated_completion["nudges"],
           mode: updated_completion["mode"]
         }}

      :noop ->
        :noop
    end
  end

  defp remaining_wall_ms(snapshot, clock) do
    case snapshot["expires_at"] do
      exp when is_integer(exp) -> exp - Clock.system_time(clock)
      _ -> nil
    end
  end

  defp response_token_limit(snapshot) do
    max_output = get_in(snapshot, ["limits", "max_output_tokens"]) || 32_768
    max(32_768, min(max_output * 2, 131_072))
  end

  defp non_empty_content?(content) when is_list(content) do
    Enum.any?(content, fn
      text when is_binary(text) -> String.trim(text) != ""
      _ -> false
    end)
  end

  defp non_empty_content?(_), do: false

  defp recover_incomplete_turn(snapshot, stop, content, calls) do
    retries = snapshot["incomplete_retries"] || 0

    if retries < @max_incomplete_retries and length(calls) <= 16 do
      # Never retain unexecuted tool_calls in history without matching tool_results.
      kept =
        Enum.reject(content, fn item -> is_map(item) and Map.has_key?(item, "tool") end)

      nudge =
        if stop == :max_tokens do
          "Your previous response hit the output token limit before finishing. " <>
            "Be concise, keep reasoning brief, and immediately issue your next tool call or final answer."
        else
          "Your previous response was incomplete. " <>
            "Continue concisely and issue your next tool call or final answer."
        end

      group =
        if non_empty_content?(kept) do
          [["assistant", kept], ["user", nudge]]
        else
          [["user", nudge]]
        end

      :telemetry.execute(
        [:ab, :agent, :incomplete_turn_retry],
        %{count: 1, attempt: retries + 1},
        %{stop_reason: stop}
      )

      snapshot
      |> Map.put("incomplete_retries", retries + 1)
      |> Map.update!("groups", &(&1 ++ [group]))
    else
      finish(snapshot, :incomplete_turn)
    end
  end

  defp apply_summary(snapshot, stop, content) do
    texts = Enum.filter(content, &is_binary/1)

    if stop in [:end_turn, :stop_sequence, :max_tokens] and texts != [] do
      text = texts |> Enum.join() |> utf8_prefix(16_384)

      snapshot
      |> Map.put("summary", Untrusted.wrap(text, "model summary") |> Untrusted.to_prompt_text())
      |> Map.update!("groups", &[List.last(&1)])
    else
      # Graceful compaction fallback (PR 9): instead of bricking the session with
      # :compaction_failed when the model returns an empty summary, drop the oldest
      # group so the run can continue safely.
      case snapshot["groups"] do
        [_oldest | [_ | _] = remaining] ->
          Map.put(snapshot, "groups", remaining)

        _ ->
          finish(snapshot, :compaction_failed)
      end
    end
  end

  defp exhaustion(%{"turns" => turns, "tokens" => tokens, "cost" => cost, "limits" => limits}) do
    cond do
      is_integer(limits["max_turns"]) and turns >= limits["max_turns"] -> :turn_budget
      is_integer(limits["max_tokens"]) and tokens >= limits["max_tokens"] -> :token_budget
      limits["max_cost_nano_usd"] && is_nil(cost) -> :cost_unavailable
      limits["max_cost_nano_usd"] && cost >= limits["max_cost_nano_usd"] -> :cost_budget
      true -> nil
    end
  end

  @prune_protect_tokens 40_000
  @prune_minimum_tokens 20_000
  @pruned_placeholder "[Old tool result content cleared]"

  defp compact?(%{"auto_compact" => false}), do: false

  defp compact?(snapshot) do
    length(snapshot["groups"]) >= 2 and
      estimate([snapshot["base"], snapshot["summary"], snapshot["groups"]]) >=
        snapshot["limits"]["context_tokens"]
  end

  # OpenCode-style pre-compaction pruning (#142): walk backward protecting the
  # most recent 40k tokens of tool outputs, clearing older tool results only
  # when at least 20k tokens can be reclaimed.
  defp prune_old_tool_outputs(%{"groups" => groups} = snapshot) when is_list(groups) do
    {rev_groups, _protected, reclaimed} =
      groups
      |> Enum.reverse()
      |> Enum.reduce({[], 0, 0}, fn group, {acc, protected, saved} ->
        {rev_msgs, next_prot, next_saved} =
          group
          |> Enum.reverse()
          |> Enum.reduce({[], protected, saved}, fn
            ["tool_result", id, text], {m_acc, prot, rec}
            when is_binary(text) and text != @pruned_placeholder ->
              toks = estimate(text)

              if prot >= @prune_protect_tokens and toks > 32 do
                {[["tool_result", id, @pruned_placeholder] | m_acc], prot, rec + toks}
              else
                {[["tool_result", id, text] | m_acc], prot + toks, rec}
              end

            msg, {m_acc, prot, rec} ->
              {[msg | m_acc], prot, rec}
          end)

        {[rev_msgs | acc], next_prot, next_saved}
      end)

    if reclaimed >= @prune_minimum_tokens do
      :telemetry.execute(
        [:ab, :agent, :context_pruned],
        %{reclaimed_tokens: reclaimed},
        %{mode: snapshot["mode"] || "native"}
      )

      {:pruned, Map.put(snapshot, "groups", rev_groups), reclaimed}
    else
      :unchanged
    end
  end

  defp prune_old_tool_outputs(_), do: :unchanged

  defp estimate(value), do: div(approx_json_bytes(value) + 3, 4)

  defp approx_json_bytes(nil), do: 4
  defp approx_json_bytes(true), do: 4
  defp approx_json_bytes(false), do: 5
  defp approx_json_bytes(v) when is_binary(v), do: byte_size(v) + 2
  defp approx_json_bytes(v) when is_integer(v), do: byte_size(Integer.to_string(v))
  defp approx_json_bytes(v) when is_float(v), do: 12

  defp approx_json_bytes(list) when is_list(list) do
    Enum.reduce(list, 2, fn item, acc -> acc + approx_json_bytes(item) + 1 end)
  end

  defp approx_json_bytes(map) when is_map(map) do
    Enum.reduce(map, 2, fn {k, v}, acc ->
      acc + approx_json_bytes(k) + approx_json_bytes(v) + 2
    end)
  end

  defp approx_json_bytes(_other), do: 8

  defp messages(snapshot, :turn) do
    # Place compaction summary AFTER the static base prefix so provider KV-cache
    # stays hot across compaction boundaries (#135).
    summary = if snapshot["summary"], do: [["system", snapshot["summary"]]], else: []
    decode(snapshot["base"] ++ summary ++ Enum.concat(snapshot["groups"]))
  end

  defp messages(snapshot, :compact) do
    older_groups = Enum.drop(snapshot["groups"], -1)

    {:ok, data} =
      AB.Data.JSON.encode_to_iodata(
        %{"summary" => snapshot["summary"], "history" => older_groups},
        canonical: true
      )

    envelope =
      data
      |> IO.iodata_to_binary()
      |> Untrusted.wrap("old conversation")
      |> Untrusted.to_prompt_text()

    [
      {:user,
       "Summarise the following history briefly for a continuing agent. Preserve facts and decisions.\n" <>
         envelope}
    ]
  end

  defp wire(messages) do
    Enum.map(messages, fn
      {role, value} -> [Atom.to_string(role), value]
      {:tool_result, id, text} -> ["tool_result", id, text]
    end)
  end

  defp decode(messages) do
    Enum.map(messages, fn
      ["user", text] -> {:user, text}
      ["system", text] -> {:system, text}
      ["assistant", content] -> {:assistant, content}
      ["tool_result", id, text] -> {:tool_result, id, text}
    end)
  end

  defp definitions(:compact, _), do: {:ok, []}

  defp definitions(:turn, context, mode, preset) do
    with :ok <- register_tools() do
      advertised =
        if mode == "freehand" do
          MapSet.new(Enum.map(@freehand_tools, & &1.name()))
        else
          MapSet.new(Enum.map(active_native_tools(preset), & &1.name()))
        end

      tools =
        Registry.list_for_model(Registry, context.actor)
        |> Enum.filter(&MapSet.member?(advertised, &1["name"]))

      {:ok, tools}
    end
  end

  defp active_native_tools(preset \\ nil) do
    cond do
      AB.Agent.Tools.DockerNative.enabled?() -> @docker_native_tools
      preset == "flagship" -> @flagship_native_tools
      true -> @native_tools
    end
  end

  defp register_tools do
    all_tools = Enum.uniq(active_native_tools() ++ @freehand_tools ++ [AB.Tools.Native.Shell])

    Enum.reduce_while(all_tools, :ok, fn module, :ok ->
      case Registry.fetch(module.name()) do
        {:ok, %{module: ^module}} ->
          {:cont, :ok}

        {:ok, _other} ->
          {:halt, {:error, :tool_registration_failed}}

        {:error, :not_found} ->
          case Registry.register(module) do
            :ok ->
              {:cont, :ok}

            {:error, :duplicate_tool} ->
              case Registry.fetch(module.name()) do
                {:ok, %{module: ^module}} -> {:cont, :ok}
                _ -> {:halt, {:error, :tool_registration_failed}}
              end

            {:error, _} = error ->
              {:halt, error}
          end

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp run_tool(store, snapshot, seq, runtime, deadline) do
    pending = snapshot["pending"]

    {read_batch, _rest} =
      Enum.split_while(pending, &MapSet.member?(@read_only_tool_names, &1["tool"]))

    if length(read_batch) >= 2 do
      run_parallel_reads(store, snapshot, read_batch, runtime, deadline)
    else
      run_single_tool(store, snapshot, seq, runtime, deadline)
    end
  end

  defp run_parallel_reads(store, snapshot, read_batch, runtime, deadline) do
    with {:ok, context} <- context(store, snapshot, runtime),
         :ok <- register_tools(),
         remaining when remaining > 0 <- Clock.remaining(runtime.clock, deadline) do
      results =
        AB.Agent.Tasks
        |> Task.Supervisor.async_stream_nolink(
          read_batch,
          fn call ->
            started = System.monotonic_time(:millisecond)
            res = execute_read_only(call["tool"], call["arguments"], context, deadline)
            dur = max(System.monotonic_time(:millisecond) - started, 0)
            {call, res, dur}
          end,
          max_concurrency: @max_parallel_reads,
          ordered: true,
          timeout: max(remaining, 1_000),
          on_timeout: :kill_task
        )
        |> Enum.zip(read_batch)
        |> Enum.map(fn
          {{:ok, {call, {:ok, output}, dur}}, _} ->
            emit(runtime, {:tool_finished, call["tool"]})

            emit(
              runtime,
              {:tool_done,
               %{
                 id: call["id"],
                 tool: call["tool"],
                 status: "completed",
                 duration_ms: dur,
                 arguments: call["arguments"]
               }}
            )

            {call, true, nil, format_live_output(output, spillover_opts(store, call["id"]))}

          {{:ok, {call, {:error, {:tool_failed, err}}, dur}}, _} ->
            emit(runtime, {:tool_finished, call["tool"]})
            {ec, _} = classify_error(err)

            emit(
              runtime,
              {:tool_done,
               %{
                 id: call["id"],
                 tool: call["tool"],
                 status: "error",
                 duration_ms: dur,
                 error_class: ec,
                 arguments: call["arguments"]
               }}
            )

            {call, false, ec, format_live_error(err, call["tool"])}

          {{:ok, {call, {:error, reason}, dur}}, _} ->
            {ec, _} = classify_error(reason)

            emit(
              runtime,
              {:tool_done,
               %{
                 id: call["id"],
                 tool: call["tool"],
                 status: "error",
                 duration_ms: dur,
                 error_class: ec,
                 arguments: call["arguments"]
               }}
            )

            {call, false, ec, format_rejection(reason, call)}

          {{:exit, reason}, call} ->
            emit(
              runtime,
              {:tool_done,
               %{
                 id: call["id"],
                 tool: call["tool"],
                 status: "error",
                 duration_ms: 0,
                 error_class: "tool_crashed",
                 arguments: call["arguments"]
               }}
            )

            {call, false, "tool_crashed", format_rejection({:tool_crashed, reason}, call)}
        end)

      updated =
        Enum.reduce(results, snapshot, fn {call, ok?, ec, text}, acc ->
          recent =
            Cascade.record_tool_call(
              acc["recent_tools"] || [],
              call["tool"],
              call["arguments"],
              ok?,
              ec
            )

          completion =
            Completion.record_tool(acc["completion"], call["tool"], ok?, call["arguments"])

          acc
          |> Map.put("recent_tools", recent)
          |> Map.put("completion", completion)
          |> add_tool_result(text, runtime.clock)
        end)
        |> maybe_write_transcript(store)

      save(store, updated)
    else
      remaining when is_integer(remaining) -> save(store, finish(snapshot, :deadline))
      error -> error
    end
  end

  defp execute_read_only(tool_name, raw_args, %Context{} = context, deadline) do
    with {:ok, %AB.Tools.Tool.Entry{} = entry} <- Registry.fetch(tool_name),
         :ok <- AB.Data.Schema.validate(entry.input_schema, raw_args),
         {:ok, authorized} <-
           Policy.authorize_input(context.actor, entry, raw_args, context.worktree) do
      case entry.module.call(authorized, context, deadline) do
        {:ok, output} ->
          redacted = Redact.redact(output, Options.secrets())

          wrapped =
            if entry.untrusted_output?,
              do: Untrusted.wrap(redacted, entry.name),
              else: redacted

          {:ok, wrapped}

        {:error, reason} ->
          redacted = Redact.redact(reason, Options.secrets())

          wrapped =
            if entry.untrusted_output?,
              do: Untrusted.wrap(redacted, entry.name),
              else: redacted

          {:error, {:tool_failed, wrapped}}
      end
    end
  end

  defp run_single_tool(store, snapshot, seq, runtime, deadline) do
    [call | _] = snapshot["pending"]

    with {:ok, context} <- context(store, snapshot, runtime),
         :ok <- register_tools(),
         true <- Clock.remaining(runtime.clock, deadline) > 0 do
      started = System.monotonic_time(:millisecond)

      result =
        AB.Tools.dispatch({store.journal, store.run}, call["tool"], call["arguments"], context,
          deadline: deadline,
          max_output_bytes: @dispatch_max_output_bytes
        )

      duration_ms = max(System.monotonic_time(:millisecond) - started, 0)

      {status_str, exit_code, error_class, output_preview} = extract_tool_diagnostics(result)

      case result do
        {:ok, _} ->
          emit(runtime, {:tool_finished, call["tool"]})

        {:error, _} ->
          :ok
      end

      emit(
        runtime,
        {:tool_done,
         %{
           id: call["id"],
           tool: call["tool"],
           status: status_str,
           duration_ms: duration_ms,
           exit_code: exit_code,
           error_class: error_class,
           arguments: call["arguments"],
           output_preview: output_preview
         }}
      )

      ok? =
        case {result, exit_code} do
          {{:ok, _}, code} when is_integer(code) and code != 0 -> false
          {{:ok, _}, _} -> true
          _ -> false
        end

      recent =
        Cascade.record_tool_call(
          snapshot["recent_tools"] || [],
          call["tool"],
          call["arguments"],
          ok?,
          error_class
        )

      completion =
        Completion.record_tool(
          snapshot["completion"],
          call["tool"],
          ok?,
          call["arguments"],
          exit_code
        )

      snapshot =
        snapshot
        |> Map.put("recent_tools", recent)
        |> Map.put("completion", completion)

      nudge =
        if ok? do
          nil
        else
          infra = Cascade.infra_nudge(recent)
          loop = Cascade.loop_nudge(recent, call["tool"], call["arguments"])

          case {infra, loop} do
            {nil, nil} -> nil
            {a, nil} -> a
            {nil, b} -> b
            {a, b} -> a <> b
          end
        end

      with {:ok, projection} <- Store.projection(store, seq + 1) do
        recover_tool(store, snapshot, projection, result, call, runtime.clock, deadline, nudge)
      end
    else
      false -> save(store, finish(snapshot, :deadline))
      error -> error
    end
  end

  defp extract_tool_diagnostics({:ok, %AB.Tools.Result{output: output}}) do
    inner =
      case output do
        %Untrusted{content: content} -> content
        other -> other
      end

    exit_code =
      case inner do
        %{"exit_code" => code} when is_integer(code) -> code
        _ -> nil
      end

    preview =
      case inner do
        %{"output" => text} when is_binary(text) -> String.slice(text, 0, 512)
        text when is_binary(text) -> String.slice(text, 0, 512)
        other -> inspect(other, limit: 10, printable_limit: 256)
      end

    {"completed", exit_code, nil, preview}
  end

  defp extract_tool_diagnostics({:ok, other}) do
    {"completed", nil, nil, inspect(other, limit: 10, printable_limit: 256)}
  end

  defp extract_tool_diagnostics({:error, reason}) do
    {error_class, preview} = classify_error(reason)
    {"error", nil, error_class, preview}
  end

  defp classify_error({:tool_failed, %Untrusted{content: inner}}), do: classify_error(inner)
  defp classify_error({:tool_failed, inner}), do: classify_error(inner)
  defp classify_error({:process_error, inner}), do: classify_error(inner)
  defp classify_error(atom) when is_atom(atom), do: {Atom.to_string(atom), Atom.to_string(atom)}

  defp classify_error({tag, detail}) when is_atom(tag) do
    {Atom.to_string(tag), inspect(detail, limit: 10, printable_limit: 256)}
  end

  defp classify_error(other) do
    {"error", inspect(other, limit: 10, printable_limit: 256)}
  end

  defp recover_tool(store, snapshot, %{intent: nil}, result, call, clock, _deadline, nudge) do
    case result do
      {:error, {:journal_error, _}} ->
        {:error, :journal_unavailable}

      {:error, reason} ->
        snapshot
        |> add_tool_result(format_rejection(reason, call) <> (nudge || ""), clock)
        |> maybe_write_transcript_end_of_batch(store)
        |> then(&save(store, &1))

      _ ->
        snapshot
        |> add_tool_result("Tool rejected." <> (nudge || ""), clock)
        |> maybe_write_transcript_end_of_batch(store)
        |> then(&save(store, &1))
    end
  end

  defp recover_tool(
         store,
         snapshot,
         %{outcome: %{status: :succeeded}},
         {:ok, %AB.Tools.Result{output: output}},
         call,
         clock,
         _deadline,
         nudge
       ) do
    text = format_live_output(output, spillover_opts(store, call["id"])) <> (nudge || "")

    snapshot
    |> add_tool_result(text, clock)
    |> maybe_write_transcript_end_of_batch(store)
    |> then(&save(store, &1))
  end

  defp recover_tool(
         store,
         snapshot,
         %{outcome: %{status: :failed}},
         {:error, {:tool_failed, err, _}},
         call,
         clock,
         _deadline,
         nudge
       ) do
    extra_hint = maybe_nearest_edit_snippet(err, call, snapshot["worktree"])

    snapshot
    |> add_tool_result(format_live_error(err, call["tool"]) <> extra_hint <> (nudge || ""), clock)
    |> maybe_write_transcript_end_of_batch(store)
    |> then(&save(store, &1))
  end

  defp recover_tool(store, snapshot, projection, result, call, clock, deadline, nudge) do
    cond do
      MapSet.member?(@read_only_tool_names, call["tool"]) and recoverable_read_error?(result) ->
        _ = Store.hold_pending(store)

        snapshot
        |> add_tool_result(format_read_interruption(call["tool"], result) <> (nudge || ""), clock)
        |> maybe_write_transcript_end_of_batch(store)
        |> then(&save(store, &1))

      Clock.remaining(clock, deadline) == 0 ->
        # Wall-clock run deadline expired while executing the tool (#150).
        save(store, finish(snapshot, :deadline))

      true ->
        snapshot =
          case hold_detail(call, result) do
            nil -> snapshot
            detail -> Map.put(snapshot, "hold_detail", detail)
          end

        restore(store, snapshot, projection, false)
    end
  end

  defp maybe_write_transcript_end_of_batch(%{"pending" => []} = snapshot, store),
    do: maybe_write_transcript(snapshot, store)

  defp maybe_write_transcript_end_of_batch(snapshot, _store), do: snapshot

  defp recoverable_read_error?({:error, {:unknown_effect, _}}), do: true
  defp recoverable_read_error?({:error, {:interrupted, _, _}}), do: true
  defp recoverable_read_error?(_), do: false

  defp format_read_interruption(tool, {:error, {:unknown_effect, _}}),
    do:
      "Tool error: #{tool} did not complete (output limit or timeout). Narrow the path, range, or query."

  defp format_read_interruption(tool, {:error, {:interrupted, class, _}}),
    do: "Tool error: #{tool} was interrupted (#{class}). Narrow the path, range, or query."

  defp hold_detail(%{"tool" => tool}, {:error, {:unknown_effect, _intent_id}}),
    do: "#{tool}: unknown_effect"

  defp hold_detail(%{"tool" => tool}, {:error, {:interrupted, class, _intent_id}}),
    do: "#{tool}: interrupted (#{class})"

  defp hold_detail(_, _), do: nil

  defp add_tool_result(snapshot, text, clock \\ nil) do
    [call | pending] = snapshot["pending"]

    final_text =
      if pending == [],
        do: text <> "\n" <> turn_meter(snapshot, clock),
        else: text

    message = ["tool_result", call["id"], final_text]

    snapshot
    |> Map.put("pending", pending)
    |> Map.update!("groups", &List.update_at(&1, -1, fn group -> group ++ [message] end))
  end

  defp usage_cost_nano_usd(%Usage{cost_nano_usd: cost}) when is_integer(cost), do: cost

  defp usage_cost_nano_usd(%Usage{provider_reported_cost: cost})
       when is_number(cost) and cost >= 0 do
    round(cost * 1_000_000_000)
  end

  defp usage_cost_nano_usd(_), do: nil

  defp turn_meter(snapshot, clock) do
    turns = snapshot["turns"] || 0
    max_turns = get_in(snapshot, ["limits", "max_turns"]) || 0
    ctx_limit = get_in(snapshot, ["limits", "context_tokens"]) || 0
    ctx_est = estimate([snapshot["base"], snapshot["summary"], snapshot["groups"]])
    tokens = snapshot["tokens"] || 0

    cache_part =
      case {snapshot["input_tokens"], snapshot["cache_read_tokens"]} do
        {inp, cached} when is_integer(inp) and inp > 0 and is_integer(cached) and cached > 0 ->
          " | cache #{div(cached * 100, inp)}%"

        _ ->
          ""
      end

    cost_part =
      case snapshot["cost"] do
        c when is_integer(c) and c > 0 ->
          " | cost $" <> :erlang.float_to_binary(c / 1_000_000_000, decimals: 4)

        _ ->
          ""
      end

    elapsed_part =
      case {clock, snapshot["started_at_ms"], snapshot["expires_at"]} do
        {clk, start, exp}
        when not is_nil(clk) and is_integer(start) and is_integer(exp) ->
          now = Clock.system_time(clk)
          secs = max(div(now - start, 1_000), 0)
          rem_s = max(div(exp - now, 1_000), 0)
          " | #{secs}s (#{rem_s}s left)"

        {clk, start, _} when not is_nil(clk) and is_integer(start) ->
          secs = max(div(Clock.system_time(clk) - start, 1_000), 0)
          " | #{secs}s"

        _ ->
          ""
      end

    wrap_up_part = wrap_up_warning(turns, max_turns, clock, snapshot)

    turns_str =
      if is_integer(max_turns) and max_turns > 0,
        do: "#{turns}/#{max_turns}",
        else: "#{turns}"

    "[meter: turn #{turns_str} | ctx ~#{format_k(ctx_est)}/#{format_k(ctx_limit)}#{cache_part} | tokens #{format_k(tokens)}#{cost_part}#{elapsed_part}#{wrap_up_part}]"
  end

  defp wrap_up_warning(turns, max_turns, clock, snapshot) do
    turns_low? = is_integer(max_turns) and max_turns > 0 and max_turns - turns <= 3

    wall_low? =
      case {clock, snapshot["expires_at"], get_in(snapshot, ["limits", "wall_ms"])} do
        {clk, exp, wall}
        when not is_nil(clk) and is_integer(exp) and is_integer(wall) and wall >= 30_000 ->
          rem_ms = exp - Clock.system_time(clk)
          rem_ms > 0 and rem_ms <= max(div(wall, 10), 20_000)

        _ ->
          false
      end

    tokens_low? =
      case {snapshot["tokens"], get_in(snapshot, ["limits", "max_tokens"])} do
        {tok, max_tok} when is_integer(tok) and is_integer(max_tok) and max_tok > 0 ->
          max_tok - tok <= div(max_tok, 10)

        _ ->
          false
      end

    cost_low? =
      case {snapshot["cost"], get_in(snapshot, ["limits", "max_cost_nano_usd"])} do
        {cost, max_cost} when is_integer(cost) and is_integer(max_cost) and max_cost > 0 ->
          max_cost - cost <= div(max_cost, 10)

        _ ->
          false
      end

    if turns_low? or wall_low? or tokens_low? or cost_low? do
      " | BUDGET LOW: finish verification and emit your final answer now"
    else
      ""
    end
  end

  defp format_k(n) when is_integer(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}k"

  defp format_k(n) when is_integer(n), do: Integer.to_string(n)
  defp format_k(_), do: "0"

  defp spillover_dir(store) do
    Path.join([Path.dirname(Path.dirname(store.log_path)), "outputs", store.run.id])
  end

  defp spillover_opts(store, call_id) do
    dir = spillover_dir(store)
    safe_id = String.replace(to_string(call_id || "call"), ~r/[^A-Za-z0-9._-]/, "_")
    %{spillover_path: Path.join(dir, safe_id <> ".txt")}
  end

  defp format_live_output(%Untrusted{} = envelope, opts) do
    text = format_tool_payload(envelope.content, opts)
    Untrusted.to_prompt_text(%Untrusted{envelope | content: text})
  end

  defp format_live_output(output, opts), do: format_tool_payload(output, opts)

  defp format_tool_payload(output, opts \\ %{})

  defp format_tool_payload(output, opts) when is_binary(output),
    do: middle_truncate(output, 16_000, 8_000, 6_000, nil, opts)

  defp format_tool_payload(
         %{
           "path" => path,
           "snapshot" => snapshot,
           "content" => content,
           "start_line" => start_line,
           "end_line" => end_line,
           "total_lines" => total_lines
         },
         opts
       )
       when is_binary(path) and is_binary(snapshot) and is_binary(content) do
    anchored = format_hashline_content(content, start_line)

    body =
      middle_truncate(
        anchored,
        12_000,
        6_000,
        5_000,
        "use start_line/end_line to read specific lines",
        opts
      )

    "path: #{path} (lines #{start_line}-#{end_line}/#{total_lines}, snapshot: #{snapshot})\n" <>
      body
  end

  defp format_tool_payload(
         %{"path" => path, "diagnostics" => diags} = map,
         opts
       )
       when is_binary(path) and is_binary(diags) and diags != "" do
    base = map |> Map.delete("diagnostics") |> JSON.encode!()
    text = "#{base}\n<diagnostics file=\"#{path}\">\n#{diags}\n</diagnostics>"
    middle_truncate(text, 16_000, 8_000, 6_000, nil, opts)
  end

  defp format_tool_payload(%{"exit_code" => 0, "cwd" => cwd, "output" => ""}, _opts)
       when is_binary(cwd) do
    "exit_code: 0 (cwd: #{cwd})\nCommand exited with status 0 and produced no output."
  end

  defp format_tool_payload(%{"exit_code" => exit_code, "cwd" => cwd, "output" => output}, opts)
       when is_integer(exit_code) and is_binary(cwd) and is_binary(output) do
    cleaned = Observation.clean_shell_output(output)
    body = middle_truncate(cleaned, 16_000, 4_000, 10_000, nil, opts)
    "exit_code: #{exit_code} (cwd: #{cwd})\n" <> body
  end

  defp format_tool_payload(%{"matches" => matches} = map, opts) when is_list(matches) do
    truncated_note = if Map.get(map, "truncated"), do: "\n[search truncated]", else: ""
    text = Observation.format_grouped_matches(matches) <> truncated_note
    middle_truncate(text, 6_000, 3_000, 2_500, nil, opts)
  end

  defp format_tool_payload(output, opts),
    do: output |> JSON.encode!() |> middle_truncate(16_000, 8_000, 6_000, nil, opts)

  defp middle_truncate(text, max_bytes, head_bytes, tail_bytes, hint, opts)

  defp middle_truncate(text, max_bytes, _head_bytes, _tail_bytes, _hint, _opts)
       when byte_size(text) <= max_bytes do
    text
  end

  defp middle_truncate(text, _max_bytes, head_bytes, tail_bytes, hint, opts) do
    omitted = byte_size(text) - head_bytes - tail_bytes
    head = utf8_prefix(text, head_bytes)
    tail = utf8_suffix(text, tail_bytes)
    spill = maybe_write_spillover(text, opts)

    extras =
      [hint, spill]
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> ""
        parts -> "; " <> Enum.join(parts, "; ")
      end

    head <> "\n...[truncated #{omitted} bytes#{extras}]...\n" <> tail
  end

  defp maybe_write_spillover(text, %{spillover_path: path}) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, text) do
      "full output saved to #{path}"
    else
      _ -> nil
    end
  end

  defp maybe_write_spillover(_, _), do: nil

  defp transcript_path(store) do
    Path.join([
      Path.dirname(Path.dirname(store.log_path)),
      "transcripts",
      store.run.id <> ".json"
    ])
  end

  defp maybe_write_transcript(%{"editable_context" => true} = snapshot, store) do
    path = transcript_path(store)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, encoded} <- AB.Data.JSON.encode_to_iodata(snapshot["groups"]),
         bin = IO.iodata_to_binary(encoded),
         :ok <- File.write(path, bin) do
      sha = :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
      snapshot |> Map.put("transcript_path", path) |> Map.put("transcript_sha", sha)
    else
      _ -> snapshot
    end
  end

  defp maybe_write_transcript(snapshot, _store), do: snapshot

  defp maybe_reload_transcript(store, %{"editable_context" => true} = snapshot) do
    path = snapshot["transcript_path"] || transcript_path(store)

    with {:ok, stat} <- File.stat(path),
         true <- stat.size > 0 and stat.size <= @max_transcript_bytes,
         {:ok, bin} <- File.read(path),
         sha = :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower),
         true <- sha != snapshot["transcript_sha"],
         {:ok, groups} <- JSON.decode(bin),
         true <- valid_groups?(groups) do
      redacted = Redact.redact(groups, Options.secrets())
      snapshot |> Map.put("groups", redacted) |> Map.put("transcript_sha", sha)
    else
      _ -> snapshot
    end
  end

  defp maybe_reload_transcript(_store, snapshot), do: snapshot

  defp valid_groups?(groups) when is_list(groups) do
    Enum.all?(groups, fn group ->
      is_list(group) and
        Enum.all?(group, fn
          ["user", text] when is_binary(text) -> true
          ["user", parts] when is_list(parts) and parts != [] -> true
          ["system", text] -> is_binary(text)
          ["assistant", content] -> is_list(content) and content != []
          ["tool_result", id, text] -> is_binary(id) and id != "" and is_binary(text)
          _ -> false
        end)
    end)
  end

  defp valid_groups?(_), do: false

  defp utf8_prefix(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin

  defp utf8_prefix(bin, max_bytes) do
    slice = binary_part(bin, 0, max_bytes)
    trim_incomplete_utf8_tail(slice)
  end

  defp trim_incomplete_utf8_tail(bin) do
    if String.valid?(bin) or byte_size(bin) == 0 do
      bin
    else
      trim_incomplete_utf8_tail(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end

  defp utf8_suffix(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin

  defp utf8_suffix(bin, max_bytes) do
    start = byte_size(bin) - max_bytes
    slice = binary_part(bin, start, max_bytes)
    trim_incomplete_utf8_head(slice)
  end

  defp trim_incomplete_utf8_head(bin) do
    if String.valid?(bin) or byte_size(bin) == 0 do
      bin
    else
      trim_incomplete_utf8_head(binary_part(bin, 1, byte_size(bin) - 1))
    end
  end

  defp format_live_error(%Untrusted{} = envelope, tool_name) do
    text = format_error_value(Redact.redact(envelope.content, Options.secrets()), tool_name)
    "Tool error: " <> Untrusted.to_prompt_text(%Untrusted{envelope | content: text})
  end

  defp format_live_error(other, tool_name) do
    "Tool error: " <> format_error_value(Redact.redact(other, Options.secrets()), tool_name)
  end

  defp format_error_value(value, tool_name \\ nil)

  defp format_error_value(
         %{
           "error" => "command_timeout",
           "timeout_ms" => ms,
           "output" => output
         },
         _tool_name
       )
       when is_integer(ms) and is_binary(output) do
    body = middle_truncate(output, 4_096, 2_000, 2_000, nil, %{})

    header =
      "Command timed out after #{ms}ms (process terminated cleanly). " <>
        "Run a targeted test file or -k filter instead of a full suite, or pass a higher timeout_ms/timeout_s."

    if body == "", do: header, else: header <> "\n" <> body
  end

  defp format_error_value(
         %{
           "error" => "output_limit_exceeded",
           "output" => output
         },
         _tool_name
       )
       when is_binary(output) do
    body = middle_truncate(output, 4_096, 2_000, 2_000, nil, %{})

    header =
      "Command output exceeded the process limit (process terminated cleanly). " <>
        "Filter or narrow the command output (for example with grep, tail, -q, or a targeted test file)."

    if body == "", do: header, else: header <> "\n" <> body
  end

  defp format_error_value(:invalid_edit_mode, _tool_name) do
    "invalid_edit_mode: provide one of: (1) old_string + new_string, " <>
      "(2) start_anchor (+ optional end_anchor) + new_string, " <>
      "(3) start_line (+ optional end_line) + new_string, or " <>
      "(4) edits: [{old_string, new_string}]."
  end

  defp format_error_value(:not_found, _tool_name) do
    "not_found: old_string did not match the file. Re-read the target lines with read_file " <>
      "and either pass exact old_string/new_string or use start_anchor/end_anchor from the read_file output."
  end

  defp format_error_value(:ambiguous_match, _tool_name) do
    "ambiguous_match: old_string matched multiple locations. Include 2-3 more surrounding lines " <>
      "of context, set replace_all: true, or use start_anchor/end_anchor."
  end

  defp format_error_value({:stale_anchor, line_no, expected, actual}, _tool_name) do
    "stale_anchor: line #{line_no} hash changed (expected #{expected}, actual #{actual}). " <>
      "Re-read the file with read_file to get current anchors."
  end

  defp format_error_value({:unsupported_shell_syntax, tag}, _tool_name) do
    "unsupported_shell_syntax (#{tag}): shell supports safe commands, inline KEY=VAL, cd, " <>
      "&&, ||, ;, 2>&1, and | head/tail/grep/wc/sort/uniq/cat. Avoid $(...), backticks, or > redirects."
  end

  defp format_error_value(:command_must_be_executable_name, _tool_name) do
    "command_must_be_executable_name: \"command\" must be a single executable name without spaces or " <>
      "shell operators (&&, ||, |, ;). Pass flags/arguments in \"args\" and chain sequential commands with \"then\"."
  end

  defp format_error_value(:enoent, "shell") do
    "enoent: file or executable not found. For shell, pass only the program name in \"command\" " <>
      "(no spaces or shell operators like &&/|) and pass arguments in \"args\" (or chain commands with \"then\")."
  end

  defp format_error_value(:enoent, tool_name) when is_binary(tool_name) do
    "enoent: target path or parent directory does not exist for #{tool_name}. Verify the relative path inside the worktree."
  end

  defp format_error_value(:enoent, _tool_name) do
    "enoent: file, directory, or executable not found."
  end

  defp format_error_value(value, _tool_name) when is_binary(value), do: value
  defp format_error_value(value, _tool_name) when is_atom(value), do: Atom.to_string(value)

  defp format_error_value(value, _tool_name) when is_map(value) or is_list(value) do
    JSON.encode!(value)
  rescue
    _ -> inspect(value, limit: 20, printable_limit: 512)
  end

  defp format_error_value(value, _tool_name), do: inspect(value, limit: 20, printable_limit: 512)

  defp format_hashline_content("", _start_line), do: ""

  defp format_hashline_content(content, start_line)
       when is_binary(content) and is_integer(start_line) and start_line >= 1 do
    normalized = String.replace(content, "\r\n", "\n")
    trimmed = String.replace_suffix(normalized, "\n", "")
    lines = String.split(trimmed, "\n")
    AB.Tools.Native.Hashline.format_lines(lines, start_line)
  end

  defp format_hashline_content(content, _start_line), do: content

  defp maybe_nearest_edit_snippet(
         :not_found,
         %{"tool" => "edit_file", "arguments" => %{"path" => raw_path, "old_string" => old_str}},
         worktree
       )
       when is_binary(raw_path) and is_binary(old_str) and is_binary(worktree) do
    with {:ok, resolved} <- AB.Platform.Path.resolve_within(worktree, raw_path),
         {:ok, bytes} <- AB.Tools.FileCache.read_bounded(resolved, 2 * 1024 * 1024),
         snippet when is_binary(snippet) <- AB.Tools.Native.Lines.nearest_region(bytes, old_str) do
      safe_snippet = Redact.redact_string(snippet, Options.secrets())

      "\nClosest matching lines in #{raw_path} (use these exact lines or start_anchor/end_anchor):\n" <>
        safe_snippet
    else
      _ -> ""
    end
  end

  defp maybe_nearest_edit_snippet(_, _, _), do: ""

  defp format_rejection(
         {:invalid_input, :schema_validation_failed},
         %{"tool" => tool_name, "arguments" => args}
       )
       when is_binary(tool_name) and is_map(args) do
    details = describe_schema_errors(tool_name, args)
    "Tool rejected: schema validation failed for #{tool_name}: #{details}"
  end

  defp format_rejection(reason, _call) do
    safe = Redact.redact(reason, Options.secrets())
    "Tool rejected: " <> inspect(safe, limit: 20, printable_limit: 512)
  end

  defp describe_schema_errors(tool_name, args) do
    with {:ok, entry} <- Registry.fetch(tool_name),
         {:error, errors} when is_list(errors) and errors != [] <-
           AB.Data.Schema.validate(entry.input_schema, args, max_errors: 5) do
      Enum.map_join(errors, "; ", fn err ->
        loc = if err.instance_path == "", do: "root", else: err.instance_path
        "#{loc} (#{err.keyword}): #{err.message}"
      end)
    else
      _ -> "check required fields and types against the tool schema"
    end
  rescue
    _ -> "check required fields and types against the tool schema"
  end

  defp tool_text(%{status: :succeeded, details: %{"output" => output} = details}) do
    text = format_tool_payload(output)

    case details do
      %{"trust" => "untrusted", "source" => source, "nonce" => nonce} ->
        Untrusted.to_prompt_text(%Untrusted{source: source, nonce: nonce, content: text})

      _ ->
        text
    end
  end

  defp tool_text(%{status: :failed, details: %{"error" => error} = details}) do
    text = format_error_value(Redact.redact(error, Options.secrets()))

    body =
      case details do
        %{"trust" => "untrusted", "source" => source, "nonce" => nonce} ->
          Untrusted.to_prompt_text(%Untrusted{source: source, nonce: nonce, content: text})

        _ ->
          text
      end

    "Tool error: " <> body
  end

  defp tool_text(%{
         status: :succeeded,
         details: %{"output_truncated" => true} = details
       }) do
    tool = Map.get(details, "tool", "tool")
    bytes = Map.get(details, "output_bytes", "unknown")

    "Tool #{tool} succeeded, but its output (#{bytes} bytes) exceeded the transport limit. " <>
      "Narrow the command, line range, or use output_mode/filter to inspect the relevant lines."
  end

  defp tool_text(_), do: "Tool did not return a usable result."

  defp context(store, snapshot, runtime) do
    path = snapshot["worktree"]

    tools =
      if snapshot["mode"] == "freehand",
        do: @freehand_tools,
        else: active_native_tools(snapshot["tool_preset"])

    base_names = Enum.map(tools, & &1.name())

    tool_names =
      if snapshot["mode"] == "freehand", do: base_names, else: Enum.uniq(["shell" | base_names])

    spill_dir = spillover_dir(store)
    _ = File.mkdir_p(spill_dir)

    with {:ok, role} <-
           Policy.role(:worker,
             allowed_tools: tool_names,
             allowed_effects: [:read, :write, :shell],
             path_scopes: [path, spill_dir]
           ),
         {:ok, actor} <- Policy.new_actor(store.run.id, role),
         {:ok, context} <-
           Context.new(
             run_id: store.run.id,
             actor: actor,
             worktree: path,
             clock: runtime.clock,
             metadata: %{
               agent_owner: Map.get(runtime, :agent_owner, self()),
               shell_backend: snapshot["shell_backend"] || "elish"
             }
           ) do
      {:ok, context}
    end
  end

  defp event_callback(runtime) do
    fn
      {:text_delta, _} ->
        mark_first_delta()
        emit(runtime, {:provider, :text_delta})

      {:reasoning_delta, _} ->
        mark_first_delta()
        emit(runtime, {:provider, :reasoning_delta})

      {:tool_input_delta, _, _} ->
        mark_first_delta()
        emit(runtime, {:provider, :tool_input_delta})

      {:gateway_rejected, _, _, _} = event ->
        emit(runtime, event)

      {kind, _} ->
        emit(runtime, {:provider, kind})

      {:tool_use_start, _, _, _} ->
        mark_first_delta()
        emit(runtime, {:provider, :tool_use_start})

      {:tool_use_stop, _, _} ->
        emit(runtime, {:provider, :tool_use_stop})
    end
  end

  defp mark_first_delta do
    if is_nil(Process.get(:ab_first_delta_ms)) do
      Process.put(:ab_first_delta_ms, System.monotonic_time(:millisecond))
    end
  end

  defp emit_turn_usage(runtime, turn, response, timing) do
    case response.usage do
      %Usage{} = usage ->
        # Provider adapters (OpenAICompatible, Anthropic) already normalize
        # usage.input_tokens as uncached input tokens; do not subtract cache_read_tokens again.
        uncached_in = max(usage.input_tokens || 0, 0)

        cost_nano =
          cond do
            is_integer(usage.cost_nano_usd) and usage.cost_nano_usd > 0 ->
              usage.cost_nano_usd

            is_number(usage.provider_reported_cost) and usage.provider_reported_cost > 0 ->
              round(usage.provider_reported_cost * 1_000_000_000)

            true ->
              nil
          end

        emit(runtime, {
          :turn_usage,
          %{
            turn: turn,
            stop_reason: response.stop_reason,
            input_tokens: uncached_in,
            output_tokens: usage.output_tokens || 0,
            reasoning_tokens: usage.reasoning_tokens,
            cache_read_tokens: usage.cache_read_tokens || 0,
            cache_write_tokens: usage.cache_write_tokens || 0,
            cost_nano_usd: cost_nano,
            reasoning_effort: Map.get(timing, :reasoning_effort),
            effort_trigger: Map.get(timing, :effort_trigger),
            model_ms: Map.get(timing, :model_ms),
            ttft_ms: Map.get(timing, :ttft_ms),
            journal_ms: Map.get(timing, :journal_ms)
          }
        })

      _ ->
        :ok
    end
  end

  defp emit(runtime, event) do
    runtime.on_event.(event)
  rescue
    _ -> :ok
  end
end
