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
      :mode,
      :editable_context,
      :adaptive_reasoning,
      :reasoning_effort,
      :repo_map_context,
      :system_prompt,
      :turn_timeout_ms,
      :max_output_tokens,
      :chunk_timeout_ms,
      :max_retries,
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

    extra =
      if Keyword.has_key?(extra, :system_prompt) do
        extra
      else
        mode = Keyword.get(extra, :mode, :native)
        Keyword.put(extra, :system_prompt, AB.Agent.CLI.default_system_prompt(mode))
      end

    Keyword.merge(base, extra)
  end

  defp await_agent(agent_id, pid, mon, brief) do
    receive do
      {:ab_agent_result, ^agent_id, %AgentResult{} = agent_res} ->
        Process.demonitor(mon, [:flush])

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

    usage_map =
      build_usage_payload(res)
      |> Map.take(["input_tokens", "output_tokens", "cache_read_tokens"])

    Result.build(%{
      plugin: id(),
      plugin_version: @version,
      status: status,
      session_id: agent_id,
      exit_code: if(status == :completed, do: 0, else: 1),
      summary: summary,
      usage: if(map_size(usage_map) > 0, do: usage_map, else: nil),
      error: error,
      run_id: brief.id,
      issue_id: brief.issue_id,
      metadata: %{
        "turns" => res.turns || 0,
        "target" => res.target,
        "cost_usd" => nano_to_usd(res.cost_nano_usd)
      }
    })
  end

  defp build_usage_payload(%AgentResult{} = res) do
    uncached_input = max(res.uncached_input_tokens || 0, 0)
    output = max(res.output_tokens || 0, 0)
    cache_read = max(res.cache_read_tokens || 0, 0)
    cache_write = max(res.cache_write_tokens || 0, 0)
    cost = nano_to_usd(res.cost_nano_usd)

    %{}
    |> maybe_put_pos("input_tokens", uncached_input)
    |> maybe_put_pos("output_tokens", output)
    |> maybe_put_pos("cache_read_tokens", cache_read)
    |> maybe_put_pos("cache_write_tokens", cache_write)
    |> maybe_put_cost("cost_usd", cost)
  end

  defp maybe_put_pos(map, key, val) when is_integer(val) and val > 0, do: Map.put(map, key, val)
  defp maybe_put_pos(map, _key, _val), do: map

  defp maybe_put_cost(map, key, val) when is_float(val) and val > 0.0, do: Map.put(map, key, val)
  defp maybe_put_cost(map, _key, _val), do: map

  defp nano_to_usd(n) when is_integer(n) and n > 0, do: Float.round(n / 1_000_000_000, 8)
  defp nano_to_usd(_), do: nil

  defp forward_agent_event({:model_started, %{turn: turn}}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:status, id(), brief.id, %{"type" => "step_start", "turn" => turn})
    )
  end

  defp forward_agent_event({:turn_usage, %{} = meta}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:status, id(), brief.id, %{
        "type" => "step_finish",
        "turn" => meta.turn,
        "reason" => to_string(meta.stop_reason)
      })
    )

    usage_payload =
      %{}
      |> maybe_put_pos("input_tokens", meta.input_tokens)
      |> maybe_put_pos("output_tokens", meta.output_tokens)
      |> maybe_put_pos("cache_read_tokens", meta.cache_read_tokens)
      |> maybe_put_pos("cache_write_tokens", meta.cache_write_tokens)
      |> maybe_put_cost("cost_usd", nano_to_usd(meta.cost_nano_usd))

    if map_size(usage_payload) > 0 do
      emit_telemetry_and_callback(
        brief.on_event,
        Event.new(:usage, id(), brief.id, usage_payload)
      )
    end
  end

  defp forward_agent_event({:tool_done, %{} = meta}, brief) do
    emit_telemetry_and_callback(
      brief.on_event,
      Event.new(:tool_call, id(), brief.id, %{
        "id" => meta.id,
        "tool" => meta.tool,
        "status" => meta.status,
        "duration_ms" => meta.duration_ms
      })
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
