defmodule AB.Agent.Cascade do
  @moduledoc """
  Adaptive reasoning-effort router ("Reasoning Sandwich") and pre-execution
  doom-loop detector for `AB.Agent.Engine` (#135).

  Keeps the exact same model across turns so the 99% KV-cache prefix stays hot,
  while modulating `reasoning_effort` per turn:
  - Turn 0 (planning / root-cause): `:medium`
  - Middle execution turns (reads, edits, routine commands): `:low`
  - External failure triggers (consecutive errors, loop detection, post-compaction): `:medium` or `:high`
  """

  alias AB.Observe.Telemetry

  @ring_size 6
  @infra_error_classes MapSet.new([
                         "guardian_unavailable",
                         "process_unavailable",
                         "spawn_failed",
                         "port_closed",
                         "shell_unavailable",
                         "helper_unavailable"
                       ])

  @type effort :: :none | :minimal | :low | :medium | :high | nil
  @type tool_sig :: %{
          required(String.t()) => String.t() | boolean()
        }

  @doc """
  Computes `{reasoning_effort, trigger_reason}` for the next model turn.

  Returns `{nil, :disabled}` when adaptive reasoning is disabled or the provider
  is `:mock`, preserving backwards compatibility with mock tests.
  """
  @spec route(map(), :turn | :compact) :: {effort(), atom()}
  def route(%{} = snapshot, :compact) do
    if adaptive_enabled?(snapshot), do: {:none, :compaction}, else: {nil, :disabled}
  end

  def route(%{} = snapshot, :turn) do
    case parse_effort(snapshot["reasoning_effort"]) do
      {:fixed, level} ->
        emit_route_telemetry(snapshot, level, :fixed)
        {level, :fixed}

      :adaptive ->
        route_adaptive_multi_tier(snapshot)

      explicit when not is_nil(explicit) ->
        emit_route_telemetry(snapshot, explicit, :explicit)
        {explicit, :explicit}

      nil ->
        if not adaptive_enabled?(snapshot) do
          {nil, :disabled}
        else
          turns = snapshot["turns"] || 0
          recent = snapshot["recent_tools"] || []
          recent_failures = Enum.count(Enum.take(recent, 3), &(&1["ok"] == false))
          loop_hit? = loop_detected?(recent)

          openrouter? =
            is_map(snapshot["failover_models"]) and
              Map.has_key?(snapshot["failover_models"], "openrouter")

          base_effort =
            if openrouter? or snapshot["mode"] == "freehand", do: :low, else: :none

          {effort, trigger} =
            cond do
              loop_hit? -> {:medium, :doom_loop_recovery}
              recent_failures >= 2 -> {:medium, :error_recovery}
              true -> {base_effort, :exec_turn}
            end

          emit_route_telemetry(snapshot, effort, trigger, turns)
          {effort, trigger}
        end
    end
  end

  @inspection_tools MapSet.new(["read_file", "search", "list_files", "inspect"])
  @edit_tools MapSet.new(["edit_file", "write_file", "create_file", "patch"])

  defp route_adaptive_multi_tier(snapshot) do
    turns = snapshot["turns"] || 0
    recent = snapshot["recent_tools"] || []
    recent_failures = Enum.count(Enum.take(recent, 3), &(&1["ok"] == false))
    latest = List.first(recent)
    latest_failed? = match?(%{"ok" => false}, latest)
    latest_tool = if is_map(latest), do: latest["tool"], else: nil
    latest_err_class = if is_map(latest), do: latest["error_class"], else: nil
    loop_hit? = loop_detected?(recent)
    completion_nudges = get_in(snapshot, ["completion", "nudges"]) || 0

    {effort, trigger} =
      cond do
        loop_hit? and recent_failures >= 3 ->
          {:high, :persistent_doom_loop}

        completion_nudges > 0 and latest_failed? ->
          {:high, :post_audit_failure}

        loop_hit? ->
          {:high, :doom_loop_recovery}

        completion_nudges > 0 ->
          {:high, :completion_audit}

        latest_err_class in ["command_stalled", "command_timeout"] ->
          {:high, :stall_or_timeout_recovery}

        recent_failures >= 2 ->
          {:high, :error_recovery}

        turns == 0 and complex_task?(snapshot) ->
          {:high, :initial_architecture}

        turns == 0 ->
          {:medium, :initial_diagnosis}

        latest_failed? ->
          {:high, :single_error_recovery}

        MapSet.member?(@edit_tools, latest_tool) ->
          {:high, :implementation_turn}

        MapSet.member?(@inspection_tools, latest_tool) ->
          {:medium, :routine_inspection}

        complex_task?(snapshot) ->
          {:high, :complex_exec_turn}

        true ->
          {:medium, :exec_turn}
      end

    emit_route_telemetry(snapshot, effort, trigger, turns)
    {effort, trigger}
  end

  defp complex_task?(snapshot) do
    base = snapshot["base"] || []

    task_text =
      base
      |> Enum.reverse()
      |> Enum.find_value("", fn
        ["user", text] when is_binary(text) -> text
        _ -> nil
      end)

    byte_size(task_text) >= 400
  end

  defp emit_route_telemetry(snapshot, effort, trigger, turns \\ nil) do
    Telemetry.execute(
      [:ab, :agent, :cascade, :route],
      %{turn: turns || snapshot["turns"] || 0},
      %{effort: effort, trigger: trigger, mode: snapshot["mode"] || "native"}
    )
  end

  @doc """
  Returns the configured `max_output_tokens` cap without artificially clamping
  frontier models (Bitter Lesson unhobbling).
  """
  @spec max_output_tokens(map(), effort()) :: pos_integer()
  def max_output_tokens(snapshot, _effort) do
    snapshot["limits"]["max_output_tokens"] || 32_768
  end

  @doc """
  Records a tool call signature into the bounded rolling ring (max #{@ring_size} entries).
  """
  @spec record_tool_call([tool_sig()], String.t(), map(), boolean(), String.t() | nil) :: [
          tool_sig()
        ]
  def record_tool_call(recent, tool_name, arguments, ok?, error_class \\ nil)
      when is_list(recent) do
    sig =
      %{
        "tool" => to_string(tool_name),
        "hash" => args_hash(arguments),
        "ok" => ok? == true
      }
      |> then(fn map ->
        if is_binary(error_class) and error_class != "" do
          Map.put(map, "error_class", error_class)
        else
          map
        end
      end)

    [sig | recent] |> Enum.take(@ring_size)
  end

  @doc """
  Checks whether recent tool calls hit a repeating infrastructure error class
  (regardless of differing command arguments). Returns `{:tripped, error_class, count}`
  when 3 or more recent consecutive calls failed with the same infrastructure error class,
  or `:ok` otherwise.
  """
  @spec infra_circuit_state([tool_sig()]) :: :ok | {:tripped, String.t(), pos_integer()}
  def infra_circuit_state(recent) when is_list(recent) do
    case recent do
      [%{"ok" => false, "error_class" => ec} | _] when is_binary(ec) ->
        if MapSet.member?(@infra_error_classes, ec) do
          streak =
            recent
            |> Enum.take_while(&(&1["ok"] == false and &1["error_class"] == ec))
            |> length()

          if streak >= 3 do
            Telemetry.execute(
              [:ab, :agent, :infra_circuit_tripped],
              %{streak: streak},
              %{error_class: ec}
            )

            {:tripped, ec, streak}
          else
            :ok
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  @doc """
  Formats a concise infrastructure circuit-breaker diagnostic nudge when
  `infra_circuit_state/1` is tripped, or returns `nil`.
  """
  @spec infra_nudge([tool_sig()]) :: String.t() | nil
  def infra_nudge(recent) when is_list(recent) do
    case infra_circuit_state(recent) do
      {:tripped, ec, streak} ->
        "\n[infra_circuit: external execution failed #{streak} consecutive times with `#{ec}`. " <>
          "The underlying process runner is degraded; do not keep retrying external commands blindly. " <>
          "Use built-in file tools or report the environment failure honestly.]"

      :ok ->
        nil
    end
  end

  @doc """
  Checks if the latest tool call indicates a repeating no-progress failure loop.
  Distinguishes productive long-running async job waits (`job_id`) from genuine
  no-progress failure loops. Returns a concise strategy-change nudge or `nil`.
  """
  @spec loop_nudge([tool_sig()], String.t(), map()) :: String.t() | nil
  def loop_nudge(recent, tool_name, arguments) when is_list(recent) do
    if is_map(arguments) and is_binary(Map.get(arguments, "job_id")) do
      nil
    else
      hash = args_hash(arguments)
      tool = to_string(tool_name)

      same_failures =
        Enum.count(recent, fn entry ->
          entry["tool"] == tool and entry["hash"] == hash and entry["ok"] == false
        end)

      if same_failures >= 2 do
        Telemetry.execute(
          [:ab, :agent, :loop_detected],
          %{count: same_failures},
          %{tool: tool}
        )

        "\n[loop_guard: `#{tool}` failed #{same_failures} times with identical arguments. " <>
          "Do not repeat this exact call; inspect the error and change strategy.]"
      else
        nil
      end
    end
  end

  @doc """
  Audits KV-cache prefix stability across a sequence of turn message lists.

  Returns `%{stable?: boolean(), prefix_hit_rate: float(), breaks: non_neg_integer()}`
  confirming that system + earlier turn prefixes remain byte-identical as turns
  append (even when `reasoning_effort` escalates between turns).
  """
  @spec audit_kv_prefix([[term()]]) :: %{
          stable?: boolean(),
          prefix_hit_rate: float(),
          breaks: non_neg_integer()
        }
  def audit_kv_prefix(turn_messages) when is_list(turn_messages) do
    pairs = Enum.zip(turn_messages, Enum.drop(turn_messages, 1))

    {hits, breaks} =
      Enum.reduce(pairs, {0, 0}, fn {prev, curr}, {h, b} ->
        if List.starts_with?(curr, prev), do: {h + 1, b}, else: {h, b + 1}
      end)

    total = max(hits + breaks, 1)
    %{stable?: breaks == 0, prefix_hit_rate: hits / total, breaks: breaks}
  end

  @doc "Computes a short deterministic SHA-256 prefix for tool arguments."
  @spec args_hash(term()) :: String.t()
  def args_hash(arguments) do
    encoded =
      try do
        JSON.encode!(arguments)
      rescue
        _ -> inspect(arguments, limit: 20, printable_limit: 256)
      end

    :crypto.hash(:sha256, encoded)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  defp loop_detected?(recent) when is_list(recent) do
    recent
    |> Enum.filter(&(&1["ok"] == false))
    |> Enum.frequencies_by(&{&1["tool"], &1["hash"]})
    |> Enum.any?(fn {_k, count} -> count >= 2 end)
  end

  defp adaptive_enabled?(%{"adaptive_reasoning" => false}), do: false
  defp adaptive_enabled?(%{"provider" => "mock"}), do: false
  defp adaptive_enabled?(%{"provider" => "failover"}), do: true
  defp adaptive_enabled?(%{"adaptive_reasoning" => true}), do: true
  defp adaptive_enabled?(_), do: false

  defp parse_effort(nil), do: nil
  defp parse_effort("fixed:none"), do: {:fixed, :none}
  defp parse_effort("fixed:minimal"), do: {:fixed, :minimal}
  defp parse_effort("fixed:low"), do: {:fixed, :low}
  defp parse_effort("fixed:medium"), do: {:fixed, :medium}
  defp parse_effort("fixed:high"), do: {:fixed, :high}
  defp parse_effort("none"), do: :none
  defp parse_effort("minimal"), do: :minimal
  defp parse_effort("low"), do: :low
  defp parse_effort("medium"), do: :medium
  defp parse_effort("high"), do: :high
  defp parse_effort("adaptive"), do: :adaptive
  defp parse_effort(:adaptive), do: :adaptive
  defp parse_effort(e) when e in [:none, :minimal, :low, :medium, :high], do: e
  defp parse_effort(_), do: nil
end
