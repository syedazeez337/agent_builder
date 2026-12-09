defmodule AB.Tools do
  @moduledoc """
  Single dispatch boundary for tool execution and security enforcement.

  `dispatch/4` takes a bound `{journal, run}` pair (as returned by
  `AB.Journal.open/4`), a tool name, raw input, and an `AB.Tools.Context`, and
  enforces the full tool lifecycle:

    1. Refuse any context carrying privileged forge credentials
       (`:forge_write`, `:forge_merge`). Privileged forge operations are
       performed by the dispatcher outside tool dispatch (rungs 12 and 13).
    2. Verify that the journal handle's own `run_id` matches both `run.id` and
       `context.run_id`, even for an empty journal.
    3. Look up the tool in `AB.Tools.Registry`. Telemetry emits the registered
       tool name after lookup succeeds, or `:unknown_tool` on a miss; caller
       input strings are never emitted as telemetry tool names.
    4. Validate arguments against the tool's compiled JSON Schema (`ab_data`).
    5. Check actor role permissions, effect class, and path scopes
       (`AB.Tools.Policy.authorize_input/4`), resolving all filesystem paths to
       explicit normalized absolute targets inside the authorized scope.
       Forbidden calls return `{:error, {:forbidden, _}}` before anything runs
       or enters the journal.
    6. Resolve a local `:task_supervisor` (rejecting `{:global, _}` and
       `{name, node}` references), reserve a supervised guard slot with a
       bounded admission call (the guard exits automatically if `:go`/`:cancel`
       does not arrive before the request deadline), then redact secrets
       (`AB.Tools.Redact`), append an `AB.Journal.EffectIntent`, and sync the
       journal before starting execution.
    7. Hold the tool callback until dispatch has received and monitored the
       worker PID, then run the tool with `max_heap_size`, a monotonic
       deadline, caller-exit monitoring for the full run, in-worker
       redaction/wrapping and `max_output_bytes` enforcement on the complete
       worker message (result plus journal copy on both success and confirmed
       error), and in-worker crash catching so raw exceptions and `:DOWN`
       reasons never leak secrets to logs, telemetry, or callers.
    8. On timeout, send an untrappable `:kill` directly to the worker process
       and wait for its `:DOWN` before returning.
    9. On completion (`{:ok, output}` or confirmed `{:error, reason}`), record
       and sync the `AB.Journal.EffectOutcome` with trust classification
       metadata, and wrap external content in `AB.Tools.Untrusted` on both
       success and error branches.
    10. On interruption (crash, heap-limit kill, timeout, supervisor loss,
        malformed return, or `{:error, {:unknown_effect, _}}`), leave the
        intent unresolved so boot reconciliation (`AB.Journal.reconcile/3`)
        marks it unknown/ambiguous instead of retrying blindly.
  """

  alias AB.Data.{Contracts, ID}
  alias AB.Journal
  alias AB.Journal.{EffectIntent, EffectOutcome, Record, Run}
  alias AB.Observe.{Clock, Fault, Label, Telemetry}
  alias AB.Tools.{Context, Policy, Redact, Registry, Result, Untrusted}
  alias AB.Tools.Tool.Entry

  @default_timeout_ms 30_000
  @default_journal_timeout_ms 5_000
  @default_max_heap_words 4_000_000
  @default_max_output_bytes 65_536
  @min_output_bytes 256
  @admission_timeout_ms 5_000
  @kill_wait_ms 200

  @typedoc "A journal bound to its `AB.Journal.Run`, as returned by `AB.Journal.open/4`."
  @type bound_journal :: {Journal.t(), Run.t()}

  @typedoc "Local supervisor reference (PID, registered atom, or local `{:via, mod, term}`)."
  @type local_supervisor :: pid() | atom() | {:via, module(), term()}

  @typedoc "Fixed interruption classification (never carries raw exceptions or secrets)."
  @type interrupt_reason ::
          :timeout
          | :raised
          | :exited
          | :thrown
          | :killed
          | :invalid_tool_return
          | :fault_injected

  @typedoc "Fixed validation error classification."
  @type validation_error ::
          :schema_validation_failed
          | :payload_too_large
          | :invalid_json_object
          | :invalid_json
          | :validation_timeout
          | :validation_overloaded

  @typedoc "Options for `dispatch/5`."
  @type dispatch_option ::
          {:registry, Registry.server()}
          | {:task_supervisor, local_supervisor()}
          | {:timeout_ms, pos_integer()}
          | {:deadline, integer()}
          | {:journal_timeout_ms, pos_integer()}
          | {:max_heap_words, pos_integer()}
          | {:max_output_bytes, pos_integer()}
          | {:intent_id, ID.t()}

  @typedoc "Tagged errors returned by `dispatch/4` and `dispatch/5`."
  @type dispatch_error ::
          {:invalid_dispatch, atom()}
          | :run_mismatch
          | {:unknown_tool, String.t()}
          | {:invalid_input, validation_error()}
          | {:forbidden, Policy.denial_reason()}
          | {:journal_error, term()}
          | {:journal_error, term(), ID.t()}
          | {:tool_failed, Untrusted.t() | term(), ID.t()}
          | {:unknown_effect, ID.t()}
          | {:output_too_large, non_neg_integer(), ID.t()}
          | {:interrupted, interrupt_reason(), ID.t()}
          | :overloaded
          | :timeout
          | :unavailable

  @doc """
  Returns the minimum allowed `:max_output_bytes` value (`256` bytes), which
  covers fixed worker control messages such as `:output_too_large` and
  `:error_output_too_large`.
  """
  @spec min_output_bytes() :: pos_integer()
  def min_output_bytes, do: @min_output_bytes

  @doc """
  Verifies that `journal` and `run` refer to the same run ID and returns a
  bound `{journal, run}` pair for `dispatch/4`.
  """
  @spec bind_journal(Journal.t(), Run.t()) :: {:ok, bound_journal()} | {:error, :run_mismatch}
  def bind_journal(%Journal{} = journal, %Run{id: run_id} = run) do
    if Journal.run_id(journal) == run_id do
      {:ok, {journal, run}}
    else
      {:error, :run_mismatch}
    end
  end

  @doc """
  Validates, authorizes, journals, and executes a registered tool under
  supervision with a deadline.

  Accepts `{journal, run}` as returned by `AB.Journal.open/4` so the journal
  handle and `context` are verified to belong to the same run.
  """
  @spec dispatch(
          bound_journal(),
          String.t(),
          map() | String.t(),
          Context.t(),
          [dispatch_option()]
        ) :: {:ok, Result.t()} | {:error, dispatch_error()}
  def dispatch(bound_journal, tool_name, input, context, opts \\ [])

  def dispatch(
        {%Journal{} = journal, %Run{} = run},
        tool_name,
        input,
        %Context{} = context,
        opts
      )
      when is_binary(tool_name) and is_list(opts) do
    started = System.monotonic_time()
    {tool_label, result} = do_dispatch(journal, run, tool_name, input, context, opts)

    Telemetry.execute(
      [:ab, :tools, :dispatch],
      %{duration: System.monotonic_time() - started},
      %{
        tool: tool_label,
        actor_id: context.actor.id,
        role: context.actor.role.name,
        outcome: elem(result, 0),
        reason: telemetry_reason(result)
      }
    )

    result
  end

  def dispatch(%Journal{}, _tool_name, _input, %Context{}, _opts) do
    {:error, {:invalid_dispatch, :unbound_journal}}
  end

  def dispatch(_journal, _tool_name, _input, _context, _opts) do
    {:error, {:invalid_dispatch, :arguments}}
  end

  defp do_dispatch(journal, run, tool_name, input, context, opts) do
    registry = Keyword.get(opts, :registry, Registry)
    task_sup = Keyword.get(opts, :task_supervisor, AB.Tools.TaskSupervisor)
    journal_timeout = Keyword.get(opts, :journal_timeout_ms, @default_journal_timeout_ms)
    max_heap_words = Keyword.get(opts, :max_heap_words, @default_max_heap_words)
    max_output_bytes = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)

    with :ok <- check_no_privileged_credentials(context),
         scoped_context = scope_context(context),
         :ok <- check_run_binding(journal, run, scoped_context, journal_timeout),
         :ok <- validate_max_output_bytes(max_output_bytes),
         {:ok, deadline} <- resolve_deadline(scoped_context.clock, opts),
         {:ok, entry} <- fetch_tool(registry, tool_name) do
      result =
        with {:ok, validated_input} <- validate_input(entry, input),
             {:ok, resolved_input} <- authorize_call(scoped_context, entry, validated_input),
             :ok <- check_remaining(scoped_context.clock, deadline),
             {:ok, intent_id} <- resolve_intent_id(opts) do
          execute_with_journal(
            journal,
            entry,
            resolved_input,
            scoped_context,
            deadline,
            intent_id,
            task_sup,
            journal_timeout,
            max_heap_words,
            max_output_bytes
          )
        end

      {entry.name, result}
    else
      {:error, _reason} = error ->
        {:unknown_tool, error}
    end
  end

  defp check_no_privileged_credentials(%Context{credentials: creds}) do
    if Policy.contains_privileged_credentials?(creds) do
      {:error, {:forbidden, :privileged_credentials_forbidden}}
    else
      :ok
    end
  end

  defp check_run_binding(
         journal,
         %Run{id: run_id},
         %Context{run_id: ctx_run_id},
         journal_timeout
       ) do
    handle_run_id = Journal.run_id(journal)

    if is_binary(handle_run_id) and handle_run_id == run_id and handle_run_id == ctx_run_id do
      case Journal.read(journal, 1, 1, journal_timeout) do
        {:ok, []} -> :ok
        {:ok, [%Record{run_id: ^handle_run_id}]} -> :ok
        {:ok, [%Record{}]} -> {:error, :run_mismatch}
        {:error, reason} -> {:error, {:journal_error, reason}}
      end
    else
      {:error, :run_mismatch}
    end
  end

  defp validate_max_output_bytes(value)
       when is_integer(value) and value >= @min_output_bytes,
       do: :ok

  defp validate_max_output_bytes(_value), do: {:error, {:invalid_dispatch, :max_output_bytes}}

  defp scope_context(%Context{} = ctx) do
    %{ctx | credentials: Policy.scope_credentials(ctx.actor.role, ctx.credentials)}
  end

  defp resolve_deadline(clock, opts) do
    case Keyword.fetch(opts, :deadline) do
      {:ok, deadline} when is_integer(deadline) ->
        {:ok, deadline}

      {:ok, _other} ->
        {:error, {:invalid_dispatch, :deadline}}

      :error ->
        timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

        if is_integer(timeout_ms) and timeout_ms > 0 do
          {:ok, Clock.monotonic_time(clock, :millisecond) + timeout_ms}
        else
          {:error, {:invalid_dispatch, :timeout_ms}}
        end
    end
  end

  defp fetch_tool(registry, tool_name) do
    case Registry.fetch(registry, tool_name) do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> {:error, {:unknown_tool, tool_name}}
      {:error, reason} -> {:error, {:invalid_dispatch, reason}}
    end
  end

  defp validate_input(%Entry{input_schema: compiled_schema} = entry, input) do
    normalized = AB.Tools.Parser.normalize(entry, input)

    case Contracts.validate_tool_arguments(compiled_schema, normalized) do
      {:ok, validated} -> {:ok, validated}
      {:error, reason} -> {:error, {:invalid_input, classify_validation_error(reason)}}
    end
  end

  defp classify_validation_error(errors) when is_list(errors), do: :schema_validation_failed
  defp classify_validation_error({:payload_too_large, _, _}), do: :payload_too_large
  defp classify_validation_error({:invalid_input, _}), do: :invalid_json_object
  defp classify_validation_error(:timeout), do: :validation_timeout
  defp classify_validation_error(:overloaded), do: :validation_overloaded
  defp classify_validation_error(_other), do: :invalid_json

  defp authorize_call(%Context{actor: actor, worktree: worktree}, %Entry{} = entry, input) do
    case Policy.authorize_input(actor, entry, input, worktree) do
      {:ok, resolved_input} ->
        {:ok, resolved_input}

      {:error, {:forbidden, reason}} = denied ->
        Telemetry.execute(
          [:ab, :tools, :policy, :denied],
          %{count: 1},
          %{
            tool: entry.name,
            effect_class: entry.effect_class,
            actor_id: actor.id,
            role: actor.role.name,
            reason: denial_tag(reason)
          }
        )

        denied
    end
  end

  defp denial_tag({tag, _detail}) when is_atom(tag), do: tag

  defp check_remaining(clock, deadline) do
    if Clock.remaining(clock, deadline) > 0, do: :ok, else: {:error, :timeout}
  end

  defp resolve_intent_id(opts) do
    case Keyword.fetch(opts, :intent_id) do
      {:ok, id} ->
        if ID.valid?(id), do: {:ok, id}, else: {:error, {:invalid_dispatch, :intent_id}}

      :error ->
        {:ok, ID.new!("tool")}
    end
  end

  defp execute_with_journal(
         journal,
         entry,
         resolved_input,
         context,
         deadline,
         intent_id,
         task_sup,
         journal_timeout,
         max_heap_words,
         max_output_bytes
       ) do
    tag = make_ref()
    owner = self()
    admission_timeout = min(Clock.remaining(context.clock, deadline), @admission_timeout_ms)

    # Reserve a supervised guard slot with a bounded call before recording the
    # intent so overload or a dead supervisor never leaves an unresolved intent.
    case start_waiting_task(
           task_sup,
           owner,
           tag,
           entry,
           resolved_input,
           context,
           deadline,
           max_heap_words,
           max_output_bytes,
           admission_timeout
         ) do
      {:ok, pid} ->
        monitor_ref = Process.monitor(pid)

        case record_and_sync_intent(
               journal,
               entry,
               resolved_input,
               context,
               intent_id,
               journal_timeout
             ) do
          :ok ->
            run_and_record_outcome(
              journal,
              entry,
              context,
              deadline,
              intent_id,
              pid,
              monitor_ref,
              tag,
              journal_timeout
            )

          {:error, reason} ->
            send(pid, {:cancel, tag})
            Process.demonitor(monitor_ref, [:flush])
            {:error, {:journal_error, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_waiting_task(
         task_sup,
         owner,
         tag,
         entry,
         resolved_input,
         context,
         deadline,
         max_heap_words,
         max_output_bytes,
         admission_timeout
       ) do
    with {:ok, pid} <- resolve_supervisor_pid(task_sup),
         true <- admission_timeout > 0 do
      guard_fun = fn ->
        guard_loop(
          owner,
          tag,
          entry,
          resolved_input,
          context,
          deadline,
          max_heap_words,
          max_output_bytes
        )
      end

      child = {{Task, :start_link, [guard_fun]}, :temporary, 5_000, :worker, [Task]}
      map_admission_result(GenServer.call(pid, {:start_child, child}, admission_timeout))
    else
      false -> {:error, :timeout}
      {:error, _reason} = error -> error
    end
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :unavailable}
  end

  defp resolve_supervisor_pid({:global, _name}) do
    {:error, {:invalid_dispatch, :remote_supervisor}}
  end

  defp resolve_supervisor_pid({_name, _node}) do
    {:error, {:invalid_dispatch, :remote_supervisor}}
  end

  defp resolve_supervisor_pid(task_sup)
       when is_pid(task_sup) or is_atom(task_sup) or
              (is_tuple(task_sup) and tuple_size(task_sup) == 3 and elem(task_sup, 0) == :via) do
    case GenServer.whereis(task_sup) do
      pid when is_pid(pid) ->
        if node(pid) == node() do
          if Process.alive?(pid), do: {:ok, pid}, else: {:error, :unavailable}
        else
          {:error, {:invalid_dispatch, :remote_supervisor}}
        end

      _other ->
        {:error, :unavailable}
    end
  end

  defp resolve_supervisor_pid(_other) do
    {:error, {:invalid_dispatch, :task_supervisor}}
  end

  defp map_admission_result({:ok, pid}) when is_pid(pid), do: {:ok, pid}
  defp map_admission_result({:error, :max_children}), do: {:error, :overloaded}
  defp map_admission_result({:error, :timeout}), do: {:error, :timeout}
  defp map_admission_result(_other), do: {:error, :unavailable}

  defp guard_loop(
         owner,
         tag,
         entry,
         resolved_input,
         context,
         deadline,
         max_heap_words,
         max_output_bytes
       ) do
    Label.set(:tool_call, entry.name)
    Process.flag(:trap_exit, true)
    owner_monitor = Process.monitor(owner)
    wait_ms = Clock.remaining(context.clock, deadline)

    if wait_ms == 0 do
      Process.demonitor(owner_monitor, [:flush])
      :ok
    else
      admission_timer =
        Clock.send_after(context.clock, self(), {:admission_timeout, tag}, wait_ms)

      receive do
        {:go, ^tag} ->
          Clock.cancel_timer(context.clock, admission_timer)
          flush_message({:admission_timeout, tag})
          guard_pid = self()
          runner_tag = make_ref()

          runner_pid =
            :proc_lib.spawn_link(fn ->
              run_tool_worker(
                guard_pid,
                runner_tag,
                entry,
                resolved_input,
                context,
                deadline,
                max_heap_words,
                max_output_bytes
              )
            end)

          # Announce worker PID and hold the tool callback until dispatch has
          # monitored the worker, so timeout can always kill the worker directly.
          send(owner, {tag, {:worker_started, runner_pid}})

          await_worker_ack(
            owner,
            owner_monitor,
            tag,
            runner_pid,
            runner_tag,
            context.clock,
            deadline
          )

        {:cancel, ^tag} ->
          Clock.cancel_timer(context.clock, admission_timer)
          Process.demonitor(owner_monitor, [:flush])
          :ok

        {:admission_timeout, ^tag} ->
          Process.demonitor(owner_monitor, [:flush])
          :ok

        {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
          Clock.cancel_timer(context.clock, admission_timer)
          :ok

        {:EXIT, _sup, _reason} ->
          Clock.cancel_timer(context.clock, admission_timer)
          Process.demonitor(owner_monitor, [:flush])
          :ok
      end
    end
  end

  defp await_worker_ack(owner, owner_monitor, tag, runner_pid, runner_tag, clock, deadline) do
    wait_ms = Clock.remaining(clock, deadline)

    if wait_ms == 0 do
      Process.demonitor(owner_monitor, [:flush])
      kill_and_wait_linked(runner_pid)
      :ok
    else
      ack_timer = Clock.send_after(clock, self(), {:ack_timeout, tag}, wait_ms)

      receive do
        {:worker_ack, ^tag} ->
          Clock.cancel_timer(clock, ack_timer)
          flush_message({:ack_timeout, tag})
          send(runner_pid, {:run_tool, runner_tag})
          await_worker(owner, owner_monitor, tag, runner_pid, runner_tag)

        {:ack_timeout, ^tag} ->
          Process.demonitor(owner_monitor, [:flush])
          kill_and_wait_linked(runner_pid)
          :ok

        {:cancel, ^tag} ->
          Clock.cancel_timer(clock, ack_timer)
          Process.demonitor(owner_monitor, [:flush])
          kill_and_wait_linked(runner_pid)
          :ok

        {:EXIT, ^runner_pid, _reason} ->
          Clock.cancel_timer(clock, ack_timer)
          Process.demonitor(owner_monitor, [:flush])
          send(owner, {tag, {:interrupted, :killed}})
          :ok

        {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
          Clock.cancel_timer(clock, ack_timer)
          kill_and_wait_linked(runner_pid)
          :ok

        {:EXIT, _sup, _reason} ->
          Clock.cancel_timer(clock, ack_timer)
          Process.demonitor(owner_monitor, [:flush])
          kill_and_wait_linked(runner_pid)
          exit(:shutdown)
      end
    end
  end

  defp await_worker(owner, owner_monitor, tag, runner_pid, runner_tag) do
    receive do
      {^runner_tag, result} ->
        Process.demonitor(owner_monitor, [:flush])
        send(owner, {tag, result})
        :ok

      {:EXIT, ^runner_pid, _reason} ->
        Process.demonitor(owner_monitor, [:flush])
        send(owner, {tag, {:interrupted, :killed}})
        :ok

      {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
        kill_and_wait_linked(runner_pid)
        :ok

      {:EXIT, _sup, _reason} ->
        Process.demonitor(owner_monitor, [:flush])
        kill_and_wait_linked(runner_pid)
        exit(:shutdown)
    end
  end

  defp kill_and_wait_linked(runner_pid) do
    Process.exit(runner_pid, :kill)

    receive do
      {:EXIT, ^runner_pid, _reason} -> :ok
    after
      @kill_wait_ms -> :ok
    end
  end

  defp run_tool_worker(
         guard_pid,
         runner_tag,
         entry,
         resolved_input,
         context,
         deadline,
         max_heap_words,
         max_output_bytes
       ) do
    Label.set(:tool_worker, entry.name)

    Logger.metadata(
      rung: 8,
      run_id: context.run_id,
      actor_id: context.actor.id,
      tool: entry.name
    )

    Process.flag(:max_heap_size, %{size: max_heap_words, kill: true, error_logger: false})

    receive do
      {:run_tool, ^runner_tag} ->
        msg =
          cond do
            Policy.contains_privileged_credentials?(context.credentials) ->
              {runner_tag, {:interrupted, :killed}}

            Clock.remaining(context.clock, deadline) == 0 ->
              {runner_tag, {:interrupted, :timeout}}

            true ->
              safe_ctx = scope_context(context)

              try do
                entry.module.call(resolved_input, safe_ctx, deadline)
                |> build_worker_message(runner_tag, entry, safe_ctx, max_output_bytes)
              rescue
                _exception -> {runner_tag, {:interrupted, :raised}}
              catch
                :exit, _reason -> {runner_tag, {:interrupted, :exited}}
                :throw, _value -> {runner_tag, {:interrupted, :thrown}}
              end
          end

        send(guard_pid, msg)
    end
  end

  defp build_worker_message({:ok, raw_output}, runner_tag, entry, context, max_output_bytes) do
    redacted = Redact.redact(raw_output, context)
    {wrapped, trust_meta} = wrap_for_trust(entry, redacted)
    journal_output = Redact.journal_safe(redacted, context)
    msg = {runner_tag, {:ok, wrapped, trust_meta, journal_output}}
    size = :erlang.external_size(msg)

    if size > max_output_bytes do
      {runner_tag, {:output_too_large, size}}
    else
      msg
    end
  end

  defp build_worker_message(
         {:error, {:unknown_effect, _reason}},
         runner_tag,
         _entry,
         _context,
         _max_bytes
       ) do
    {runner_tag, {:unknown_effect}}
  end

  defp build_worker_message({:error, tool_error}, runner_tag, entry, context, max_output_bytes) do
    redacted_error = Redact.redact(tool_error, context)
    {wrapped_error, trust_meta} = wrap_for_trust(entry, redacted_error)
    journal_error = Redact.journal_safe(redacted_error, context)
    msg = {runner_tag, {:error, wrapped_error, trust_meta, journal_error}}
    size = :erlang.external_size(msg)

    if size > max_output_bytes do
      {runner_tag, {:error_output_too_large, size}}
    else
      msg
    end
  end

  defp build_worker_message(_malformed, runner_tag, _entry, _context, _max_output_bytes) do
    {runner_tag, {:interrupted, :invalid_tool_return}}
  end

  defp record_and_sync_intent(
         journal,
         entry,
         resolved_input,
         context,
         intent_id,
         journal_timeout
       ) do
    redacted_args = Redact.journal_safe(resolved_input, context)

    intent = %EffectIntent{
      id: intent_id,
      operation: entry.name,
      arguments: redacted_args
    }

    fault_meta = %{tool: entry.name, intent_id: intent_id}

    with :ok <- Fault.point([:ab, :tools, :before_intent], fault_meta),
         {:ok, _record} <- Journal.record_intent(journal, intent, journal_timeout),
         {:ok, _seq} <- Journal.sync(journal, journal_timeout) do
      :ok
    end
  end

  defp run_and_record_outcome(
         journal,
         entry,
         context,
         deadline,
         intent_id,
         pid,
         monitor_ref,
         tag,
         journal_timeout
       ) do
    case Fault.point([:ab, :tools, :before_run], %{tool: entry.name, intent_id: intent_id}) do
      :ok ->
        remaining = Clock.remaining(context.clock, deadline)

        if remaining == 0 do
          send(pid, {:cancel, tag})
          Process.demonitor(monitor_ref, [:flush])
          {:error, {:interrupted, :timeout, intent_id}}
        else
          timer_ref = Clock.send_after(context.clock, self(), {:tool_timeout, tag}, remaining)
          send(pid, {:go, tag})

          await_task(
            journal,
            entry,
            context,
            deadline,
            intent_id,
            pid,
            monitor_ref,
            nil,
            tag,
            timer_ref,
            journal_timeout
          )
        end

      {:error, _reason} ->
        send(pid, {:cancel, tag})
        Process.demonitor(monitor_ref, [:flush])
        {:error, {:interrupted, :fault_injected, intent_id}}
    end
  end

  defp await_task(
         journal,
         entry,
         context,
         deadline,
         intent_id,
         pid,
         monitor_ref,
         worker,
         tag,
         timer_ref,
         journal_timeout
       ) do
    receive do
      {^tag, {:worker_started, worker_pid}} ->
        worker_ref = Process.monitor(worker_pid)
        ack_meta = %{tool: entry.name, intent_id: intent_id}
        _ = Fault.point([:ab, :tools, :before_worker_ack], ack_meta)

        if Clock.remaining(context.clock, deadline) == 0 do
          Clock.cancel_timer(context.clock, timer_ref)
          flush_message({:tool_timeout, tag})
          terminate_guard_and_worker(pid, monitor_ref, {worker_pid, worker_ref}, tag)
          {:error, {:interrupted, :timeout, intent_id}}
        else
          send(pid, {:worker_ack, tag})

          await_task(
            journal,
            entry,
            context,
            deadline,
            intent_id,
            pid,
            monitor_ref,
            {worker_pid, worker_ref},
            tag,
            timer_ref,
            journal_timeout
          )
        end

      {^tag, {:ok, wrapped, trust_meta, journal_output}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)

        finalize_success(
          journal,
          entry,
          intent_id,
          wrapped,
          trust_meta,
          journal_output,
          journal_timeout
        )

      {^tag, {:output_too_large, size}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)
        finalize_oversized_output(journal, entry, intent_id, size, journal_timeout)

      {^tag, {:error, wrapped_error, trust_meta, journal_error}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)

        finalize_failure(
          journal,
          entry,
          intent_id,
          wrapped_error,
          trust_meta,
          journal_error,
          journal_timeout
        )

      {^tag, {:error_output_too_large, size}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)
        finalize_oversized_error(journal, entry, intent_id, size, journal_timeout)

      {^tag, {:unknown_effect}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)
        # Leave the intent unresolved so boot reconciliation handles it.
        {:error, {:unknown_effect, intent_id}}

      {^tag, {:interrupted, class}} ->
        cleanup_wait(context.clock, timer_ref, monitor_ref, worker, tag)
        # Leave the intent unresolved so boot reconciliation marks it unknown.
        {:error, {:interrupted, class, intent_id}}

      {:DOWN, ^monitor_ref, :process, ^pid, _reason} ->
        Clock.cancel_timer(context.clock, timer_ref)
        demonitor_worker(worker)
        flush_message({:tool_timeout, tag})
        # Never expose raw :DOWN reasons; leave the intent unresolved.
        {:error, {:interrupted, :killed, intent_id}}

      {:tool_timeout, ^tag} ->
        terminate_guard_and_worker(pid, monitor_ref, worker, tag)
        # Leave the intent unresolved so boot reconciliation marks it unknown.
        {:error, {:interrupted, :timeout, intent_id}}
    end
  end

  defp finalize_success(
         journal,
         entry,
         intent_id,
         wrapped,
         trust_meta,
         journal_output,
         journal_timeout
       ) do
    details =
      Map.merge(trust_meta, %{
        "tool" => entry.name,
        "output" => journal_output
      })

    outcome = %EffectOutcome{
      intent_id: intent_id,
      status: :succeeded,
      details: details
    }

    with :ok <- Fault.point([:ab, :tools, :after_run], %{tool: entry.name, intent_id: intent_id}),
         {:ok, _record} <- Journal.record_outcome(journal, outcome, journal_timeout),
         {:ok, _seq} <- Journal.sync(journal, journal_timeout) do
      {:ok,
       %Result{
         intent_id: intent_id,
         tool: entry.name,
         output: wrapped,
         untrusted: entry.untrusted_output?
       }}
    else
      {:error, reason} ->
        {:error, {:journal_error, reason, intent_id}}
    end
  end

  defp finalize_oversized_output(journal, entry, intent_id, size, journal_timeout) do
    trust = if entry.untrusted_output?, do: "untrusted", else: "trusted"

    outcome = %EffectOutcome{
      intent_id: intent_id,
      status: :succeeded,
      details: %{
        "tool" => entry.name,
        "trust" => trust,
        "output_truncated" => true,
        "output_bytes" => size
      }
    }

    with {:ok, _record} <- Journal.record_outcome(journal, outcome, journal_timeout),
         {:ok, _seq} <- Journal.sync(journal, journal_timeout) do
      {:error, {:output_too_large, size, intent_id}}
    else
      {:error, reason} ->
        {:error, {:journal_error, reason, intent_id}}
    end
  end

  defp finalize_failure(
         journal,
         entry,
         intent_id,
         wrapped_error,
         trust_meta,
         journal_error,
         journal_timeout
       ) do
    details =
      Map.merge(trust_meta, %{
        "tool" => entry.name,
        "error" => journal_error
      })

    outcome = %EffectOutcome{
      intent_id: intent_id,
      status: :failed,
      details: details
    }

    with {:ok, _record} <- Journal.record_outcome(journal, outcome, journal_timeout),
         {:ok, _seq} <- Journal.sync(journal, journal_timeout) do
      {:error, {:tool_failed, wrapped_error, intent_id}}
    else
      {:error, reason} ->
        {:error, {:journal_error, reason, intent_id}}
    end
  end

  defp finalize_oversized_error(journal, entry, intent_id, size, journal_timeout) do
    {wrapped_error, trust_meta} = wrap_for_trust(entry, :error_output_too_large)

    details =
      Map.merge(trust_meta, %{
        "tool" => entry.name,
        "error" => "error_output_too_large",
        "error_truncated" => true,
        "error_bytes" => size
      })

    outcome = %EffectOutcome{
      intent_id: intent_id,
      status: :failed,
      details: details
    }

    with {:ok, _record} <- Journal.record_outcome(journal, outcome, journal_timeout),
         {:ok, _seq} <- Journal.sync(journal, journal_timeout) do
      {:error, {:tool_failed, wrapped_error, intent_id}}
    else
      {:error, reason} ->
        {:error, {:journal_error, reason, intent_id}}
    end
  end

  defp wrap_for_trust(%Entry{untrusted_output?: true, name: name}, value) do
    envelope = Untrusted.wrap(value, name)
    {envelope, %{"trust" => "untrusted", "source" => envelope.source, "nonce" => envelope.nonce}}
  end

  defp wrap_for_trust(%Entry{untrusted_output?: false}, value) do
    {value, %{"trust" => "trusted"}}
  end

  defp cleanup_wait(clock, timer_ref, monitor_ref, worker, tag) do
    Clock.cancel_timer(clock, timer_ref)
    Process.demonitor(monitor_ref, [:flush])
    demonitor_worker(worker)
    flush_message({:tool_timeout, tag})
  end

  defp demonitor_worker(nil), do: :ok
  defp demonitor_worker({_pid, ref}), do: Process.demonitor(ref, [:flush])

  defp terminate_guard_and_worker(guard_pid, guard_ref, worker, tag) do
    # Kill the worker directly with an untrappable :kill so a worker that traps
    # exits cannot survive the guard's termination.
    case worker do
      {worker_pid, worker_ref} -> kill_and_await_down(worker_pid, worker_ref)
      nil -> :ok
    end

    kill_and_await_down(guard_pid, guard_ref)
    kill_late_worker_if_started(tag)
    flush_tag(tag)
  end

  defp kill_late_worker_if_started(tag) do
    receive do
      {^tag, {:worker_started, late_worker}} ->
        late_ref = Process.monitor(late_worker)
        kill_and_await_down(late_worker, late_ref)
    after
      0 -> :ok
    end
  end

  defp kill_and_await_down(pid, ref) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @kill_wait_ms ->
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  defp flush_message(message) do
    receive do
      ^message -> :ok
    after
      0 -> :ok
    end
  end

  defp flush_tag(tag) do
    receive do
      {^tag, _result} -> flush_tag(tag)
    after
      0 -> :ok
    end
  end

  defp telemetry_reason({:ok, _result}), do: nil
  defp telemetry_reason({:error, :run_mismatch}), do: :run_mismatch
  defp telemetry_reason({:error, :overloaded}), do: :overloaded
  defp telemetry_reason({:error, :timeout}), do: :timeout
  defp telemetry_reason({:error, :unavailable}), do: :unavailable
  defp telemetry_reason({:error, {tag, _}}) when is_atom(tag), do: tag
  defp telemetry_reason({:error, {tag, _, _}}) when is_atom(tag), do: tag
end
