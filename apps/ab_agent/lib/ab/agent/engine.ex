defmodule AB.Agent.Engine do
  @moduledoc false

  alias AB.Agent.{Options, Result, Store}
  alias AB.Observe.Clock
  alias AB.Provider.{Error, Request, Usage}
  alias AB.Tools.{Context, Policy, Redact, Registry, Untrusted}

  @tools [
    AB.Tools.Native.ReadFile,
    AB.Tools.Native.Search,
    AB.Tools.Native.EditFile,
    AB.Tools.Native.CreateFile,
    AB.Tools.Native.Shell,
    AB.Agent.Tools.Write,
    AB.Agent.Tools.List
  ]
  @tool_names Enum.map(@tools, & &1.name())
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
      recovered = apply_tail(snapshot, projection)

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

  defp apply_tail(snapshot, %{intent: nil}), do: snapshot

  defp apply_tail(snapshot, %{intent: %{operation: operation}, outcome: %{status: :ambiguous}})
       when operation in ["model_turn", "model_compaction"] do
    snapshot |> Map.update!("turns", &(&1 + 1)) |> finish(:model_outcome_unknown)
  end

  defp apply_tail(snapshot, %{outcome: %{status: :ambiguous}}),
    do: finish(snapshot, :tool_outcome_unknown)

  defp apply_tail(snapshot, %{outcome: outcome}),
    do: add_tool_result(snapshot, tool_text(outcome))

  def step(store, snapshot, seq, runtime, deadline) do
    cond do
      snapshot["result"] -> {:ok, store, snapshot, seq}
      Clock.remaining(runtime.clock, deadline) == 0 -> save(store, finish(snapshot, :deadline))
      reason = exhaustion(snapshot) -> save(store, finish(snapshot, reason))
      snapshot["pending"] != [] -> run_tool(store, snapshot, seq, runtime, deadline)
      compact?(snapshot) -> model(store, snapshot, runtime, deadline, :compact)
      true -> model(store, snapshot, runtime, deadline, :turn)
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
    {status, report} = Map.fetch!(@reasons, reason)

    %Result{
      status: status,
      reason: reason,
      report: report,
      turns: snapshot["turns"] || 0,
      tokens: snapshot["tokens"] || 0,
      cost_nano_usd: snapshot["cost"],
      target: snapshot["target"]
    }
  end

  defp finish(snapshot, reason), do: Map.put(snapshot, "result", Atom.to_string(reason))

  defp save(store, snapshot) do
    with {:ok, seq} <- Store.checkpoint(store, snapshot), do: {:ok, store, snapshot, seq}
  end

  defp model(store, snapshot, runtime, deadline, kind) do
    operation = if kind == :compact, do: "model_compaction", else: "model_turn"

    with {:ok, context} <- context(store, snapshot, runtime),
         {:ok, tools} <- definitions(kind, context),
         {:ok, intent, seq} <- Store.intent(store, operation) do
      turn_timeout = snapshot["limits"]["turn_timeout_ms"] || 180_000
      timeout = min(turn_timeout, Clock.remaining(runtime.clock, deadline))

      if timeout == 0 do
        record_model(store, intent, :failed, finish(snapshot, :deadline))
      else
        max_output = snapshot["limits"]["max_output_tokens"] || 16_384

        request = %Request{
          model: snapshot["model"],
          messages: messages(snapshot, kind),
          tools: tools,
          max_tokens: min(max_output, snapshot["limits"]["max_tokens"] - snapshot["tokens"])
        }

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

        handle_model_outcome(outcome, request, store, snapshot, {intent, seq}, runtime, kind)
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
         kind
       ) do
    secrets = Options.secrets()

    target =
      if response.target, do: Redact.redact_string(Atom.to_string(response.target), secrets)

    updated =
      snapshot
      |> account(response, request)
      |> Map.put("target", target)
      |> apply_response(response, secrets, kind)

    with {:ok, _, _, _} = checkpoint <- record_model(store, intent, :succeeded, updated, target) do
      emit(runtime, {:model_finished, target})
      checkpoint
    end
  end

  defp handle_model_outcome(
         {:error, %Error{type: :timeout_unknown_outcome}},
         _request,
         store,
         snapshot,
         {intent, seq},
         _runtime,
         _kind
       ) do
    with {:ok, _} <- Store.outcome(store, intent, :ambiguous, nil),
         {:ok, projection} <- Store.projection(store, seq) do
      restore(store, snapshot, projection, false)
    end
  end

  defp handle_model_outcome({:error, %Error{type: type}}, _, store, snapshot, {intent, _}, _, _) do
    reason =
      if type in [:overloaded, :rate_limited, :transport, :server_error, :unavailable],
        do: :provider_unavailable,
        else: :provider_failed

    updated = snapshot |> Map.update!("turns", &(&1 + 1)) |> finish(reason)
    record_model(store, intent, :failed, updated)
  end

  defp record_model(store, intent, status, snapshot, target \\ nil) do
    with {:ok, seq} <- Store.outcome(store, intent, status, snapshot, target),
         do: {:ok, store, snapshot, seq}
  end

  defp account(snapshot, response, request) do
    {tokens, cost} =
      case response.usage do
        %Usage{} = usage ->
          {usage.input_tokens + usage.output_tokens + usage.cache_read_tokens +
             usage.cache_write_tokens, usage_cost_nano_usd(usage)}

        nil ->
          {estimate([wire(request.messages), response.content]), nil}
      end

    snapshot
    |> Map.update!("turns", &(&1 + 1))
    |> Map.update!("tokens", &(&1 + tokens))
    |> Map.update!("cost", fn total ->
      if is_integer(total) and is_integer(cost), do: total + cost
    end)
  end

  defp apply_response(snapshot, response, secrets, kind) do
    content = Redact.redact(response.content, secrets)
    stop = response.stop_reason
    calls = Enum.filter(content, &is_map/1)

    cond do
      snapshot["limits"]["max_cost_nano_usd"] && is_nil(snapshot["cost"]) ->
        finish(snapshot, :cost_unavailable)

      snapshot["tokens"] > snapshot["limits"]["max_tokens"] ->
        finish(snapshot, :token_budget)

      snapshot["limits"]["max_cost_nano_usd"] &&
          snapshot["cost"] > snapshot["limits"]["max_cost_nano_usd"] ->
        finish(snapshot, :cost_budget)

      estimate(content) > 32_768 ->
        finish(snapshot, :context_too_large)

      kind == :compact ->
        apply_summary(snapshot, stop, content)

      stop == :tool_use and calls != [] and length(calls) <= 16 ->
        snapshot
        |> Map.update!("groups", &(&1 ++ [[["assistant", content]]]))
        |> Map.put("pending", calls)

      stop in [:end_turn, :stop_sequence] and calls == [] ->
        snapshot
        |> Map.update!("groups", &(&1 ++ [[["assistant", content]]]))
        |> finish(:completed)

      true ->
        finish(snapshot, :incomplete_turn)
    end
  end

  defp apply_summary(snapshot, stop, content) do
    texts = Enum.filter(content, &is_binary/1)

    if stop in [:end_turn, :stop_sequence, :max_tokens] and texts != [] do
      text = Enum.join(texts)

      if byte_size(text) <= 16_384 do
        snapshot
        |> Map.put("summary", Untrusted.wrap(text, "model summary") |> Untrusted.to_prompt_text())
        |> Map.update!("groups", &[List.last(&1)])
      else
        finish(snapshot, :compaction_failed)
      end
    else
      finish(snapshot, :compaction_failed)
    end
  end

  defp exhaustion(%{"turns" => turns, "tokens" => tokens, "cost" => cost, "limits" => limits}) do
    cond do
      turns >= limits["max_turns"] -> :turn_budget
      tokens >= limits["max_tokens"] -> :token_budget
      limits["max_cost_nano_usd"] && is_nil(cost) -> :cost_unavailable
      limits["max_cost_nano_usd"] && cost >= limits["max_cost_nano_usd"] -> :cost_budget
      true -> nil
    end
  end

  defp compact?(snapshot) do
    length(snapshot["groups"]) >= 2 and
      estimate([snapshot["base"], snapshot["summary"], snapshot["groups"]]) >=
        snapshot["limits"]["context_tokens"]
  end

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
    summary = if snapshot["summary"], do: [["system", snapshot["summary"]]], else: []
    decode(summary ++ snapshot["base"] ++ Enum.concat(snapshot["groups"]))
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

  defp definitions(:turn, context) do
    with :ok <- register_tools() do
      {:ok, Registry.list_for_model(Registry, context.actor)}
    end
  end

  defp register_tools do
    Enum.reduce_while(@tools, :ok, fn module, :ok ->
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
    [call | _] = snapshot["pending"]

    with {:ok, context} <- context(store, snapshot, runtime),
         :ok <- register_tools(),
         true <- Clock.remaining(runtime.clock, deadline) > 0 do
      result =
        AB.Tools.dispatch({store.journal, store.run}, call["tool"], call["arguments"], context,
          deadline: deadline
        )

      case result do
        {:ok, _} -> emit(runtime, {:tool_finished, call["tool"]})
        _ -> :ok
      end

      with {:ok, projection} <- Store.projection(store, seq + 1) do
        recover_tool(store, snapshot, projection, result)
      end
    else
      false -> save(store, finish(snapshot, :deadline))
      error -> error
    end
  end

  defp recover_tool(store, snapshot, %{intent: nil}, result) do
    case result do
      {:error, {:journal_error, _}} -> {:error, :journal_unavailable}
      {:error, reason} -> save(store, add_tool_result(snapshot, format_rejection(reason)))
      _ -> save(store, add_tool_result(snapshot, "Tool rejected."))
    end
  end

  defp recover_tool(
         store,
         snapshot,
         %{outcome: %{status: :succeeded}},
         {:ok, %AB.Tools.Result{output: output}}
       ) do
    save(store, add_tool_result(snapshot, format_live_output(output)))
  end

  defp recover_tool(
         store,
         snapshot,
         %{outcome: %{status: :failed}},
         {:error, {:tool_failed, err, _}}
       ) do
    save(store, add_tool_result(snapshot, format_live_error(err)))
  end

  defp recover_tool(store, snapshot, projection, _),
    do: restore(store, snapshot, projection, false)

  defp add_tool_result(snapshot, text) do
    [call | pending] = snapshot["pending"]

    final_text =
      if pending == [],
        do: text <> "\n" <> turn_meter(snapshot),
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

  defp turn_meter(snapshot) do
    turns = snapshot["turns"] || 0
    max_turns = get_in(snapshot, ["limits", "max_turns"]) || 0
    ctx_limit = get_in(snapshot, ["limits", "context_tokens"]) || 0
    ctx_est = estimate([snapshot["base"], snapshot["summary"], snapshot["groups"]])
    tokens = snapshot["tokens"] || 0

    cost_part =
      case snapshot["cost"] do
        c when is_integer(c) and c > 0 ->
          " | cost $" <> :erlang.float_to_binary(c / 1_000_000_000, decimals: 4)

        _ ->
          ""
      end

    "[meter: turn #{turns}/#{max_turns} | ctx ~#{format_k(ctx_est)}/#{format_k(ctx_limit)} | tokens #{format_k(tokens)}#{cost_part}]"
  end

  defp format_k(n) when is_integer(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}k"

  defp format_k(n) when is_integer(n), do: Integer.to_string(n)
  defp format_k(_), do: "0"

  defp format_live_output(%Untrusted{} = envelope) do
    text = format_tool_payload(envelope.content)
    Untrusted.to_prompt_text(%Untrusted{envelope | content: text})
  end

  defp format_live_output(output), do: format_tool_payload(output)

  defp format_tool_payload(output) when is_binary(output),
    do: middle_truncate(output, 16_000, 8_000, 6_000)

  defp format_tool_payload(%{
         "path" => path,
         "snapshot" => snapshot,
         "content" => content,
         "start_line" => start_line,
         "end_line" => end_line,
         "total_lines" => total_lines
       })
       when is_binary(path) and is_binary(snapshot) and is_binary(content) do
    body =
      middle_truncate(
        content,
        20_000,
        10_000,
        8_000,
        "use start_line/end_line to read specific lines"
      )

    "path: #{path} (lines #{start_line}-#{end_line}/#{total_lines}, snapshot: #{snapshot})\n" <>
      body
  end

  defp format_tool_payload(%{"exit_code" => exit_code, "cwd" => cwd, "output" => output})
       when is_integer(exit_code) and is_binary(cwd) and is_binary(output) do
    body = middle_truncate(output, 12_000, 4_000, 6_000)
    "exit_code: #{exit_code} (cwd: #{cwd})\n" <> body
  end

  defp format_tool_payload(%{"matches" => matches} = map) when is_list(matches) do
    lines =
      Enum.map(matches, fn
        %{"path" => p, "line" => l, "text" => t} -> "#{p}:#{l}: #{t}"
        other -> JSON.encode!(other)
      end)

    truncated_note = if Map.get(map, "truncated"), do: "\n[search truncated]", else: ""
    text = Enum.join(lines, "\n") <> truncated_note
    middle_truncate(text, 12_000, 6_000, 4_000)
  end

  defp format_tool_payload(output),
    do: output |> JSON.encode!() |> middle_truncate(16_000, 8_000, 6_000)

  defp middle_truncate(text, max_bytes, head_bytes, tail_bytes, hint \\ nil)

  defp middle_truncate(text, max_bytes, _head_bytes, _tail_bytes, _hint)
       when byte_size(text) <= max_bytes do
    text
  end

  defp middle_truncate(text, _max_bytes, head_bytes, tail_bytes, hint) do
    omitted = byte_size(text) - head_bytes - tail_bytes
    head = utf8_prefix(text, head_bytes)
    tail = utf8_suffix(text, tail_bytes)
    suffix = if hint, do: "; " <> hint, else: ""
    head <> "\n...[truncated #{omitted} bytes#{suffix}]...\n" <> tail
  end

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

  defp format_live_error(%Untrusted{} = envelope) do
    text = format_error_value(Redact.redact(envelope.content, Options.secrets()))
    "Tool error: " <> Untrusted.to_prompt_text(%Untrusted{envelope | content: text})
  end

  defp format_live_error(other) do
    "Tool error: " <> format_error_value(Redact.redact(other, Options.secrets()))
  end

  defp format_error_value(value) when is_binary(value), do: value
  defp format_error_value(value) when is_atom(value), do: Atom.to_string(value)

  defp format_error_value(value) when is_map(value) or is_list(value) do
    JSON.encode!(value)
  rescue
    _ -> inspect(value, limit: 20, printable_limit: 512)
  end

  defp format_error_value(value), do: inspect(value, limit: 20, printable_limit: 512)

  defp format_rejection(reason) do
    safe = Redact.redact(reason, Options.secrets())
    "Tool rejected: " <> inspect(safe, limit: 20, printable_limit: 512)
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

  defp tool_text(_), do: "Tool did not return a usable result."

  defp context(store, snapshot, runtime) do
    path = snapshot["worktree"]

    with {:ok, role} <-
           Policy.role(:worker,
             allowed_tools: @tool_names,
             allowed_effects: [:read, :write, :shell],
             path_scopes: [path]
           ),
         {:ok, actor} <- Policy.new_actor(store.run.id, role),
         {:ok, context} <-
           Context.new(
             run_id: store.run.id,
             actor: actor,
             worktree: path,
             clock: runtime.clock,
             metadata: %{agent_owner: self()}
           ) do
      {:ok, context}
    end
  end

  defp event_callback(runtime) do
    fn
      {:text_delta, _} -> emit(runtime, {:provider, :text_delta})
      {:tool_input_delta, _, _} -> emit(runtime, {:provider, :tool_input_delta})
      {:gateway_rejected, _, _, _} = event -> emit(runtime, event)
      {kind, _} -> emit(runtime, {:provider, kind})
      {:tool_use_start, _, _, _} -> emit(runtime, {:provider, :tool_use_start})
      {:tool_use_stop, _, _} -> emit(runtime, {:provider, :tool_use_stop})
    end
  end

  defp emit(runtime, event) do
    runtime.on_event.(event)
  rescue
    _ -> :ok
  end
end
