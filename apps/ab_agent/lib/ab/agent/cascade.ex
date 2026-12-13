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
    explicit = parse_effort(snapshot["reasoning_effort"])

    cond do
      explicit == :adaptive ->
        route_adaptive_minimal_low(snapshot)

      not is_nil(explicit) ->
        {explicit, :explicit}

      not adaptive_enabled?(snapshot) ->
        {nil, :disabled}

      true ->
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

        Telemetry.execute(
          [:ab, :agent, :cascade, :route],
          %{turn: turns},
          %{effort: effort, trigger: trigger, mode: snapshot["mode"] || "native"}
        )

        {effort, trigger}
    end
  end

  defp route_adaptive_minimal_low(snapshot) do
    turns = snapshot["turns"] || 0
    recent = snapshot["recent_tools"] || []
    recent_failures = Enum.count(Enum.take(recent, 3), &(&1["ok"] == false))
    latest_failed? = match?([%{"ok" => false} | _], recent)
    loop_hit? = loop_detected?(recent)

    {effort, trigger} =
      cond do
        loop_hit? -> {:medium, :doom_loop_recovery}
        recent_failures >= 2 -> {:low, :error_recovery}
        latest_failed? -> {:low, :single_error_recovery}
        turns == 0 -> {:low, :initial_diagnosis}
        true -> {:minimal, :exec_turn}
      end

    Telemetry.execute(
      [:ab, :agent, :cascade, :route],
      %{turn: turns},
      %{effort: effort, trigger: trigger, mode: snapshot["mode"] || "native"}
    )

    {effort, trigger}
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
  Checks if the latest tool call indicates a repeating failure loop.
  Returns a concise strategy-change nudge string or `nil`.
  """
  @spec loop_nudge([tool_sig()], String.t(), map()) :: String.t() | nil
  def loop_nudge(recent, tool_name, arguments) when is_list(recent) do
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
