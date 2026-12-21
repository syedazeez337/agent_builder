defmodule AB.Web.Console.Hub do
  @moduledoc """
  Live factory console state hub and PubSub broadcaster (Rung 16).

  Bridges durable `AB.Factory` ledger issues and live `AB.Agent` runs to
  `AB.Web.ConsoleLive` over `AB.Web.PubSub`, supporting real-time transcript
  and tool-call streaming, pause/resume/cancel controls, gate decisions,
  budget tracking, and interactive owner questions.
  """

  use GenServer

  alias AB.Agent
  alias AB.Factory

  @topic "ab:console"

  @type run_status ::
          :queued | :running | :paused | :held_for_owner | :completed | :failed | :cancelled

  @spec topic() :: String.t()
  def topic, do: @topic

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Resets hub state (primarily for isolated tests)."
  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @doc "Configures an optional `AB.Factory` ledger root and imports its issues."
  @spec attach_factory(String.t(), GenServer.server()) :: {:ok, [map()]} | {:error, term()}
  def attach_factory(root, server \\ __MODULE__) when is_binary(root) do
    GenServer.call(server, {:attach_factory, root})
  end

  @doc "Returns the current factory root if configured."
  @spec factory_root(GenServer.server()) :: String.t() | nil
  def factory_root(server \\ __MODULE__), do: GenServer.call(server, :factory_root)

  @doc "Lists all tracked runs in newest-first order."
  @spec list_runs(GenServer.server()) :: [map()]
  def list_runs(server \\ __MODULE__), do: GenServer.call(server, :list_runs)

  @doc "Fetches one run by ID."
  @spec get_run(String.t(), GenServer.server()) :: {:ok, map()} | {:error, :not_found}
  def get_run(id, server \\ __MODULE__), do: GenServer.call(server, {:get_run, id})

  @doc "Registers or updates a live run and broadcasts it to console subscribers."
  @spec put_run(map(), GenServer.server()) :: {:ok, map()}
  def put_run(attrs, server \\ __MODULE__) when is_map(attrs) do
    GenServer.call(server, {:put_run, attrs})
  end

  @doc "Appends a streaming transcript entry to a run."
  @spec append_transcript(String.t(), String.t(), String.t(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def append_transcript(run_id, role, text, server \\ __MODULE__) do
    GenServer.call(server, {:append_transcript, run_id, role, text})
  end

  @doc "Records a tool call on a run."
  @spec record_tool_call(String.t(), map(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def record_tool_call(run_id, tool_call, server \\ __MODULE__) when is_map(tool_call) do
    GenServer.call(server, {:record_tool_call, run_id, tool_call})
  end

  @doc "Updates a run's budget counters."
  @spec update_budget(String.t(), map(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def update_budget(run_id, budget_patch, server \\ __MODULE__) when is_map(budget_patch) do
    GenServer.call(server, {:update_budget, run_id, budget_patch})
  end

  @doc "Records a gate decision on a run."
  @spec record_gate_decision(String.t(), map(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def record_gate_decision(run_id, gate, server \\ __MODULE__) when is_map(gate) do
    GenServer.call(server, {:record_gate_decision, run_id, gate})
  end

  @doc "Raises an owner question on a run (moving it to :held_for_owner)."
  @spec ask_owner(String.t(), String.t(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def ask_owner(run_id, prompt, server \\ __MODULE__) when is_binary(prompt) do
    GenServer.call(server, {:ask_owner, run_id, prompt})
  end

  @doc """
  Answers an owner question (and optionally applies `:approve` or `:reject` to
  the linked Tier C `AB.Factory` ledger issue when attached).
  """
  @spec answer_owner(String.t(), String.t(), :approve | :reject | nil, GenServer.server()) ::
          {:ok, map()} | {:error, term()}
  def answer_owner(run_id, answer, decision \\ nil, server \\ __MODULE__)
      when is_binary(answer) and decision in [:approve, :reject, nil] do
    GenServer.call(server, {:answer_owner, run_id, answer, decision})
  end

  @doc "Pauses a live running run."
  @spec pause_run(String.t(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def pause_run(run_id, server \\ __MODULE__), do: GenServer.call(server, {:pause_run, run_id})

  @doc "Resumes a paused run."
  @spec resume_run(String.t(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def resume_run(run_id, server \\ __MODULE__), do: GenServer.call(server, {:resume_run, run_id})

  @doc "Cancels a run (and cancels the linked `AB.Agent` run if present)."
  @spec cancel_run(String.t(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def cancel_run(run_id, server \\ __MODULE__), do: GenServer.call(server, {:cancel_run, run_id})

  @doc "Queues a new issue (in `AB.Factory` if attached, plus in the live console)."
  @spec add_issue(map(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def add_issue(fields, server \\ __MODULE__) when is_map(fields) do
    GenServer.call(server, {:add_issue, fields})
  end

  @impl true
  def init(_opts) do
    Process.set_label(:ab_web_console_hub)
    Process.flag(:max_heap_size, %{size: 4_000_000, kill: true, error_logger: false})

    handler_id = {:ab_web_console_hub, self()}

    :telemetry.attach_many(
      handler_id,
      [
        [:ab, :factory, :dispatcher, :dispatched],
        [:ab, :factory, :dispatcher, :completed],
        [:ab, :factory, :dispatcher, :paused],
        [:ab, :factory, :dispatcher, :resumed],
        [:ab, :factory, :dispatcher, :cancelled]
      ],
      &__MODULE__.handle_factory_telemetry/4,
      self()
    )

    {:ok, %{factory_root: nil, order: [], runs: %{}, seq: 0, handler_id: handler_id}}
  end

  @impl true
  def terminate(_reason, %{handler_id: handler_id}) do
    :telemetry.detach(handler_id)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  @doc false
  def handle_factory_telemetry(event, _measurements, metadata, pid) do
    if Process.alive?(pid) do
      send(pid, {:factory_telemetry, event, metadata})
    end

    :ok
  end

  @impl true
  def handle_call(:reset, _from, state) do
    broadcast({:reset})
    {:reply, :ok, %{state | factory_root: nil, order: [], runs: %{}, seq: 0}}
  end

  def handle_call(:factory_root, _from, state) do
    {:reply, state.factory_root, state}
  end

  def handle_call(:list_runs, _from, state) do
    runs = Enum.map(state.order, &Map.fetch!(state.runs, &1))
    {:reply, runs, state}
  end

  def handle_call({:get_run, id}, _from, state) do
    case Map.fetch(state.runs, id) do
      {:ok, run} -> {:reply, {:ok, run}, state}
      :error -> {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:attach_factory, root}, _from, state) do
    case Factory.status(root) do
      {:ok, issues} ->
        state =
          Enum.reduce(issues, %{state | factory_root: root}, fn issue, acc ->
            run = run_from_factory_issue(issue, root)
            insert_or_update_run(acc, run)
          end)

        runs = Enum.map(state.order, &Map.fetch!(state.runs, &1))
        broadcast({:synced, runs})
        {:reply, {:ok, runs}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:put_run, attrs}, _from, state) do
    {run, state} = build_run(attrs, state)
    state = insert_or_update_run(state, run)
    broadcast({:run_updated, run})
    {:reply, {:ok, run}, state}
  end

  def handle_call({:append_transcript, run_id, role, text}, _from, state) do
    update_run(state, run_id, fn run, seq ->
      entry = %{id: "tr-#{seq}", role: role, text: text}
      %{run | transcript: run.transcript ++ [entry]}
    end)
  end

  def handle_call({:record_tool_call, run_id, tool_call}, _from, state) do
    update_run(state, run_id, fn run, seq ->
      entry =
        Map.merge(
          %{id: "tc-#{seq}", tool: "unknown", status: "ok", summary: ""},
          tool_call
        )

      %{run | tool_calls: run.tool_calls ++ [entry]}
    end)
  end

  def handle_call({:update_budget, run_id, patch}, _from, state) do
    update_run(state, run_id, fn run, _seq ->
      %{run | budget: Map.merge(run.budget, patch)}
    end)
  end

  def handle_call({:record_gate_decision, run_id, gate}, _from, state) do
    update_run(state, run_id, fn run, _seq ->
      next_status =
        case Map.get(gate, :decision) do
          :held_for_owner -> :held_for_owner
          :ready_to_merge -> :completed
          :rejected -> :failed
          _ -> run.status
        end

      %{run | gate: gate, status: next_status}
    end)
  end

  def handle_call({:ask_owner, run_id, prompt}, _from, state) do
    update_run(state, run_id, fn run, seq ->
      question = %{
        id: "q-#{seq}",
        prompt: prompt,
        status: :pending,
        answer: nil,
        decision: nil
      }

      %{run | status: :held_for_owner, owner_question: question}
    end)
  end

  def handle_call({:answer_owner, run_id, answer, decision}, _from, state) do
    case Map.fetch(state.runs, run_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, run} ->
        with :ok <- maybe_apply_factory_decision(run, decision) do
          seq = state.seq + 1
          trimmed = String.trim(answer)

          updated_question =
            case run.owner_question do
              nil ->
                %{
                  id: "q-#{seq}",
                  prompt: "Owner decision",
                  status: :answered,
                  answer: trimmed,
                  decision: decision
                }

              q ->
                %{q | status: :answered, answer: trimmed, decision: decision}
            end

          next_status =
            case decision do
              :reject -> :failed
              :approve -> :running
              nil -> :running
            end

          updated_run =
            run
            |> Map.put(:status, next_status)
            |> Map.put(:owner_question, updated_question)
            |> Map.update!(:transcript, fn tr ->
              tr ++
                [%{id: "tr-#{seq}", role: "owner", text: format_owner_note(trimmed, decision)}]
            end)

          next_state = %{state | seq: seq, runs: Map.put(state.runs, run_id, updated_run)}
          broadcast({:run_updated, updated_run})
          {:reply, {:ok, updated_run}, next_state}
        else
          {:error, _} = err -> {:reply, err, state}
        end
    end
  end

  def handle_call({:pause_run, run_id}, _from, state) do
    case Map.fetch(state.runs, run_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, %{status: status} = run} when status in [:running, :queued] ->
        with :ok <- maybe_pause_factory(run) do
          updated = %{run | status: :paused}
          next_state = %{state | runs: Map.put(state.runs, run_id, updated)}
          broadcast({:run_updated, updated})
          {:reply, {:ok, updated}, next_state}
        else
          {:error, _} = err -> {:reply, err, state}
        end

      {:ok, %{status: status}} ->
        {:reply, {:error, {:cannot_pause, status}}, state}
    end
  end

  def handle_call({:resume_run, run_id}, _from, state) do
    case Map.fetch(state.runs, run_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, %{status: :paused} = run} ->
        with :ok <- maybe_resume_factory(run) do
          updated = %{run | status: :running}
          next_state = %{state | runs: Map.put(state.runs, run_id, updated)}
          broadcast({:run_updated, updated})
          {:reply, {:ok, updated}, next_state}
        else
          {:error, _} = err -> {:reply, err, state}
        end

      {:ok, %{status: status}} ->
        {:reply, {:error, {:cannot_resume, status}}, state}
    end
  end

  def handle_call({:cancel_run, run_id}, _from, state) do
    case Map.fetch(state.runs, run_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, run} ->
        with :ok <- maybe_cancel_factory(run) do
          if is_binary(run.agent_run_id) do
            _ = Agent.cancel(run.agent_run_id)
          end

          updated = %{run | status: :cancelled}
          next_state = %{state | runs: Map.put(state.runs, run_id, updated)}
          broadcast({:run_updated, updated})
          {:reply, {:ok, updated}, next_state}
        else
          {:error, _} = err -> {:reply, err, state}
        end
    end
  end

  def handle_call({:add_issue, fields}, _from, state) do
    case state.factory_root do
      nil ->
        attrs = %{
          title: Map.get(fields, "title", "Untitled issue"),
          repo: Map.get(fields, "repo", "local/repo"),
          base: Map.get(fields, "base", "main"),
          tier: Map.get(fields, "tier", "A"),
          status: :queued
        }

        {run, state} = build_run(attrs, state)
        state = insert_or_update_run(state, run)
        broadcast({:run_updated, run})
        {:reply, {:ok, run}, state}

      root ->
        case Factory.add(root, fields) do
          {:ok, id} ->
            {:ok, issue} = Factory.status(root, id)
            run = run_from_factory_issue(issue, root)
            state = insert_or_update_run(state, run)
            broadcast({:run_updated, run})
            {:reply, {:ok, run}, state}

          {:error, _} = err ->
            {:reply, err, state}
        end
    end
  end

  @impl true
  def handle_info({:factory_telemetry, event, %{issue_id: issue_id} = meta}, state) do
    case Map.fetch(state.runs, issue_id) do
      {:ok, run} ->
        next_status =
          case event do
            [:ab, :factory, :dispatcher, :dispatched] ->
              :running

            [:ab, :factory, :dispatcher, :paused] ->
              :paused

            [:ab, :factory, :dispatcher, :resumed] ->
              :running

            [:ab, :factory, :dispatcher, :cancelled] ->
              :cancelled

            [:ab, :factory, :dispatcher, :completed] ->
              status_from_outcome(meta[:outcome], run.status)

            _ ->
              run.status
          end

        updated = %{run | status: next_status}
        next_state = %{state | runs: Map.put(state.runs, issue_id, updated)}
        broadcast({:run_updated, updated})
        {:noreply, next_state}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp status_from_outcome(:merged, _prev), do: :completed
  defp status_from_outcome(:held_for_owner, _prev), do: :held_for_owner
  defp status_from_outcome(:failed, _prev), do: :failed
  defp status_from_outcome(:error, _prev), do: :failed
  defp status_from_outcome(_, prev), do: prev

  defp maybe_pause_factory(%{factory_root: root, issue_id: issue_id})
       when is_binary(root) and is_binary(issue_id) do
    case Factory.pause_issue(root, issue_id) do
      :ok -> :ok
      {:error, :not_running} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_pause_factory(_run), do: :ok

  defp maybe_resume_factory(%{factory_root: root, issue_id: issue_id})
       when is_binary(root) and is_binary(issue_id) do
    case Factory.resume_issue(root, issue_id) do
      :ok -> :ok
      {:error, :not_running} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_resume_factory(_run), do: :ok

  defp maybe_cancel_factory(%{factory_root: root, issue_id: issue_id})
       when is_binary(root) and is_binary(issue_id) do
    case Factory.cancel_issue(root, issue_id) do
      {:ok, _} -> :ok
      {:error, :issue_not_found} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_cancel_factory(_run), do: :ok

  defp maybe_apply_factory_decision(%{factory_root: root, issue_id: issue_id}, decision)
       when is_binary(root) and is_binary(issue_id) and decision in [:approve, :reject] do
    case Factory.decide(root, issue_id, decision) do
      {:ok, _} -> :ok
      {:error, :not_held_for_owner} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_apply_factory_decision(_run, _decision), do: :ok

  defp format_owner_note("", decision) when not is_nil(decision),
    do: "Owner decision: #{decision}"

  defp format_owner_note(text, nil), do: "Owner answer: #{text}"
  defp format_owner_note(text, decision), do: "Owner (#{decision}): #{text}"

  defp update_run(state, run_id, fun) do
    case Map.fetch(state.runs, run_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, run} ->
        seq = state.seq + 1
        updated = fun.(run, seq)
        next_state = %{state | seq: seq, runs: Map.put(state.runs, run_id, updated)}
        broadcast({:run_updated, updated})
        {:reply, {:ok, updated}, next_state}
    end
  end

  defp build_run(attrs, state) do
    seq = state.seq + 1
    id = Map.get(attrs, :id) || "run-#{seq}"

    default_budget = %{
      turns: 0,
      max_turns: 200,
      tokens: 0,
      max_tokens: 4_000_000,
      cost_nano_usd: 0,
      max_cost_nano_usd: 1_000_000_000
    }

    run = %{
      id: id,
      issue_id: Map.get(attrs, :issue_id),
      factory_root: Map.get(attrs, :factory_root),
      agent_run_id: Map.get(attrs, :agent_run_id),
      title: Map.get(attrs, :title, "Factory run #{id}"),
      repo: Map.get(attrs, :repo, "local/repo"),
      base: Map.get(attrs, :base, "main"),
      tier: Map.get(attrs, :tier, "A"),
      status: Map.get(attrs, :status, :running),
      transcript: Map.get(attrs, :transcript, []),
      tool_calls: Map.get(attrs, :tool_calls, []),
      gate: Map.get(attrs, :gate),
      owner_question: Map.get(attrs, :owner_question),
      budget: Map.merge(default_budget, Map.get(attrs, :budget, %{}))
    }

    {run, %{state | seq: seq}}
  end

  defp run_from_factory_issue(issue, root) do
    status =
      case issue.phase do
        :queued -> :queued
        :held_for_owner -> :held_for_owner
        :merged -> :completed
        :failed -> :failed
        _ -> :running
      end

    owner_question =
      if issue.phase == :held_for_owner do
        %{
          id: "q-#{issue.id}",
          prompt: "Tier C issue '#{issue.title}' requires owner approval before merge.",
          status: :pending,
          answer: nil,
          decision: nil
        }
      else
        nil
      end

    %{
      id: issue.id,
      issue_id: issue.id,
      factory_root: root,
      agent_run_id: nil,
      title: issue.title,
      repo: issue.repo,
      base: issue.base,
      tier: issue.tier,
      status: status,
      transcript: [],
      tool_calls: [],
      gate: %{phase: issue.phase, tier: issue.tier, head: issue.head, findings: issue.findings},
      owner_question: owner_question,
      budget: %{
        turns: 0,
        max_turns: 200,
        tokens: 0,
        max_tokens: 4_000_000,
        cost_nano_usd: 0,
        max_cost_nano_usd: 1_000_000_000
      }
    }
  end

  defp insert_or_update_run(state, run) do
    order =
      if Map.has_key?(state.runs, run.id),
        do: state.order,
        else: [run.id | state.order]

    %{state | order: order, runs: Map.put(state.runs, run.id, run)}
  end

  defp broadcast(event) do
    Phoenix.PubSub.broadcast(AB.Web.PubSub, @topic, {:console_event, event})
  end
end
