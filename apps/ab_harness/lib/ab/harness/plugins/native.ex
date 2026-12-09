defmodule AB.Harness.Plugins.Native do
  @moduledoc """
  Built-in worker-engine plugin backed by `AB.Agent` (rung 10).

  Always available with no external binaries installed (Decision D5).
  """

  @behaviour AB.Harness.Plugin

  alias AB.Agent
  alias AB.Agent.Result, as: AgentResult
  alias AB.Harness.{Brief, Event, Plugin, Result}
  alias AB.Observe.Telemetry

  @version "0.1.0"

  @impl true
  def id, do: "native"

  @impl true
  def capabilities do
    %Plugin.Capabilities{
      external?: false,
      streaming?: true,
      modes: [:build, :review, :plan],
      resume?: true,
      structured_output?: true
    }
  end

  @impl true
  def discover(_opts \\ []) do
    info = %Plugin.Info{
      id: id(),
      module: __MODULE__,
      available?: true,
      capabilities: capabilities(),
      version: @version,
      min_version: @version
    }

    Telemetry.execute([:ab, :harness, :discover], %{count: 1}, %{plugin: id(), available: true})
    {:ok, info}
  end

  @impl true
  def execute(%Brief{} = brief, opts \\ []) do
    agent_opts = build_agent_opts(brief, opts)

    case Agent.start(agent_opts) do
      {:ok, agent_id, pid} ->
        if runner_pid = Keyword.get(opts, :runner_pid) do
          send(runner_pid, {:ab_harness_register_cancel, fn -> Agent.cancel(agent_id) end})
        end

        emit_telemetry_and_callback(
          brief.on_event,
          Event.new(:started, id(), brief.id, %{"session_id" => agent_id})
        )

        mon = Process.monitor(pid)
        await_agent(agent_id, pid, mon, brief)

      {:error, reason} ->
        Result.build(%{
          plugin: id(),
          plugin_version: @version,
          status: :failed,
          run_id: brief.id,
          issue_id: brief.issue_id,
          summary: "native agent failed to start",
          error: %{
            "code" => "native_start_failed",
            "message" => "AB.Agent.start/1 failed: #{inspect(reason)}",
            "retryable" => false
          }
        })
    end
  end

  defp build_agent_opts(%Brief{} = brief, opts) do
    cfg = brief.config
    merged = Keyword.merge(Map.to_list(cfg), opts)

    base = [
      worktree: brief.worktree,
      task: brief.task,
      wall_ms: brief.timeout_ms,
      clock: brief.clock,
      notify: self(),
      on_event: fn ev -> forward_agent_event(ev, brief) end
    ]

    optional_keys = [
      :root,
      :provider,
      :adapter,
      :provider_options,
      :model,
      :instruction_files,
      :skill_files,
      :max_turns,
      :max_tokens,
      :max_cost_nano_usd,
      :context_tokens
    ]

    extra = Keyword.take(merged, optional_keys)

    extra =
      if Keyword.get(extra, :provider) == :failover,
        do: Keyword.delete(extra, :model),
        else: extra

    Keyword.merge(base, extra)
  end

  defp await_agent(agent_id, pid, mon, brief) do
    receive do
      {:ab_agent_result, ^agent_id, %AgentResult{} = agent_res} ->
        Process.demonitor(mon, [:flush])

        if is_integer(agent_res.tokens) and agent_res.tokens > 0 do
          emit_telemetry_and_callback(
            brief.on_event,
            Event.new(:usage, id(), brief.id, %{"output_tokens" => agent_res.tokens})
          )
        end

        emit_telemetry_and_callback(
          brief.on_event,
          Event.new(:completed, id(), brief.id, %{
            "status" => Atom.to_string(agent_res.status),
            "turns" => agent_res.turns || 0
          })
        )

        map_agent_result(agent_id, agent_res, brief)

      {:DOWN, ^mon, :process, ^pid, reason} ->
        receive do
          {:ab_agent_result, ^agent_id, %AgentResult{} = agent_res} ->
            map_agent_result(agent_id, agent_res, brief)
        after
          50 ->
            Result.build(%{
              plugin: id(),
              plugin_version: @version,
              status: :unknown,
              session_id: agent_id,
              run_id: brief.id,
              issue_id: brief.issue_id,
              summary: "native agent process exited without terminal result",
              error: %{
                "code" => "native_agent_exited",
                "message" => "AB.Agent process exited: #{inspect(reason)}",
                "retryable" => false
              }
            })
        end
    after
      brief.timeout_ms + 2_000 ->
        _ = Agent.cancel(agent_id)
        Process.demonitor(mon, [:flush])

        Result.build(%{
          plugin: id(),
          plugin_version: @version,
          status: :unknown,
          session_id: agent_id,
          run_id: brief.id,
          issue_id: brief.issue_id,
          summary: "native agent timed out",
          error: %{
            "code" => "timeout",
            "message" => "native agent exceeded timeout",
            "retryable" => false
          }
        })
    end
  end

  defp map_agent_result(agent_id, %AgentResult{} = res, brief) do
    {status, error} =
      case res.status do
        :completed ->
          {:completed, nil}

        :held ->
          {:blocked,
           %{
             "code" => "operator_hold",
             "message" => "native agent held for operator reconciliation: #{inspect(res.reason)}",
             "retryable" => false
           }}

        :cancelled ->
          {:cancelled,
           %{
             "code" => "cancelled",
             "message" => "native agent run cancelled",
             "retryable" => false
           }}

        other ->
          {:failed,
           %{
             "code" => Atom.to_string(other),
             "message" => "native agent stopped with #{other}: #{inspect(res.reason)}",
             "retryable" => false
           }}
      end

    summary =
      cond do
        is_binary(res.report) and String.trim(res.report) != "" -> res.report
        status == :completed -> "completed"
        true -> "native agent ended with #{res.status}"
      end

    Result.build(%{
      plugin: id(),
      plugin_version: @version,
      status: status,
      session_id: agent_id,
      exit_code: if(status == :completed, do: 0, else: 1),
      summary: summary,
      usage: %{"output_tokens" => max(res.tokens || 0, 0)},
      error: error,
      run_id: brief.id,
      issue_id: brief.issue_id,
      metadata: %{"turns" => res.turns || 0, "target" => res.target}
    })
  end

  defp forward_agent_event({:provider, :tool_use_start}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:tool_call, id(), brief.id, %{"tool" => "native_tool", "status" => "started"})
    )
  end

  defp forward_agent_event({:provider, :message_start}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:status, id(), brief.id, %{"type" => "step_start"})
    )
  end

  defp forward_agent_event({:gateway_rejected, target, _status, reason}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:error, id(), brief.id, %{
        "message" => "gateway_rejected #{target}: #{inspect(reason)}"
      })
    )
  end

  defp forward_agent_event(_other, _brief), do: :ok

  defp emit_telemetry_and_callback(fun, %Event{} = event) do
    Telemetry.execute(
      [:ab, :harness, :event],
      %{count: 1},
      %{
        plugin: event.plugin,
        run_id: event.run_id,
        type: event.type,
        payload: event.payload
      }
    )

    if is_function(fun, 1) do
      try do
        fun.(event)
        :ok
      rescue
        _ -> :ok
      end
    else
      :ok
    end
  end
end
