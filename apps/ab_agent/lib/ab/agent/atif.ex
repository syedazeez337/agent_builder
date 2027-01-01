defmodule AB.Agent.ATIF do
  @moduledoc """
  Incremental ATIF-compatible JSONL trajectory exporter for Harbor and
  Hugging Face Harness Leaderboard auditing.

  Appends bounded, secret-redacted event lines (`session_start`, `model_turn`,
  `tool_call`, `session_end`) without crashing the agent if disk writes fail.
  """

  alias AB.Agent.Options
  alias AB.Observe.Telemetry
  alias AB.Tools.Redact

  @max_preview_bytes 1_024

  @doc "Appends one redacted ATIF JSONL event record to `path`."
  @spec append(String.t() | nil, map()) :: :ok
  def append(nil, _event), do: :ok
  def append("", _event), do: :ok

  def append(path, %{} = event) when is_binary(path) do
    secrets = Options.secrets()

    record =
      event
      |> Map.put_new("timestamp", DateTime.utc_now() |> DateTime.to_iso8601())
      |> Map.put_new("schema", "atif/v1")
      |> redact_values(secrets)

    line = JSON.encode!(record) <> "\n"
    _ = File.mkdir_p(Path.dirname(path))

    case File.write(path, line, [:append]) do
      :ok ->
        :ok

      {:error, reason} ->
        Telemetry.execute(
          [:ab, :agent, :atif, :write_error],
          %{count: 1},
          %{reason: inspect(reason)}
        )

        :ok
    end
  rescue
    error ->
      Telemetry.execute(
        [:ab, :agent, :atif, :write_error],
        %{count: 1},
        %{reason: Exception.message(error)}
      )

      :ok
  end

  defp redact_values(map, secrets) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, Redact.redact_string(v, secrets)}
      {k, v} when is_map(v) -> {k, redact_values(v, secrets)}
      {k, v} when is_list(v) -> {k, Enum.map(v, &redact_values(&1, secrets))}
      other -> other
    end)
  end

  defp redact_values(list, secrets) when is_list(list) do
    Enum.map(list, &redact_values(&1, secrets))
  end

  defp redact_values(v, secrets) when is_binary(v), do: Redact.redact_string(v, secrets)
  defp redact_values(v, _secrets), do: v

  @doc "Builds an `on_event` callback that streams incremental ATIF records to `path`."
  @spec event_sink(String.t() | nil, String.t()) :: (term() -> :ok)
  def event_sink(nil, _session_id), do: fn _ -> :ok end
  def event_sink("", _session_id), do: fn _ -> :ok end

  def event_sink(path, session_id) when is_binary(path) do
    fn
      {:model_started, %{turn: turn, kind: kind} = meta} ->
        %{
          "type" => "turn_start",
          "session_id" => session_id,
          "turn" => turn,
          "kind" => to_string(kind)
        }
        |> maybe_put("reasoning_effort", Map.get(meta, :reasoning_effort))
        |> maybe_put("effort_trigger", Map.get(meta, :effort_trigger))
        |> then(&append(path, &1))

      {:turn_usage, %{} = meta} ->
        record =
          %{
            "type" => "model_turn",
            "session_id" => session_id,
            "turn" => meta.turn,
            "stop_reason" => to_string(meta.stop_reason),
            "uncached_input_tokens" => meta.input_tokens,
            "output_tokens" => meta.output_tokens,
            "cache_read_tokens" => meta.cache_read_tokens,
            "cache_write_tokens" => meta.cache_write_tokens,
            "cost_nano_usd" => meta.cost_nano_usd
          }
          |> maybe_put("reasoning_effort", Map.get(meta, :reasoning_effort))
          |> maybe_put("effort_trigger", Map.get(meta, :effort_trigger))
          |> maybe_put("reasoning_tokens", Map.get(meta, :reasoning_tokens))
          |> maybe_put("model_ms", Map.get(meta, :model_ms))
          |> maybe_put("ttft_ms", Map.get(meta, :ttft_ms))
          |> maybe_put("journal_ms", Map.get(meta, :journal_ms))

        append(path, record)

      {:completion_gate, %{} = meta} ->
        %{
          "type" => "completion_gate",
          "session_id" => session_id,
          "decision" => to_string(Map.get(meta, :decision, :unknown))
        }
        |> maybe_put("reason", maybe_to_string(Map.get(meta, :reason)))
        |> maybe_put("attempt", Map.get(meta, :attempt))
        |> maybe_put("mode", maybe_to_string(Map.get(meta, :mode)))
        |> then(&append(path, &1))

      {:context_pruned, %{} = meta} ->
        append(path, %{
          "type" => "context_pruned",
          "session_id" => session_id,
          "reclaimed_tokens" => Map.get(meta, :reclaimed_tokens, 0)
        })

      {:critic_review, %{} = meta} ->
        %{
          "type" => "critic_review",
          "session_id" => session_id,
          "done" => Map.get(meta, :done),
          "round" => Map.get(meta, :round, 1),
          "duration_ms" => Map.get(meta, :duration_ms, 0)
        }
        |> maybe_put("critic_model", Map.get(meta, :critic_model))
        |> maybe_put("critic_mode", maybe_to_string(Map.get(meta, :critic_mode)))
        |> maybe_put("feedback_bytes", Map.get(meta, :feedback_bytes))
        |> maybe_put("error", maybe_to_string(Map.get(meta, :error)))
        |> then(&append(path, &1))

      {:tool_done, %{} = meta} ->
        record =
          %{
            "type" => "tool_call",
            "session_id" => session_id,
            "call_id" => meta.id,
            "tool" => meta.tool,
            "status" => meta.status,
            "duration_ms" => meta.duration_ms
          }
          |> maybe_put("exit_code", Map.get(meta, :exit_code))
          |> maybe_put("error_class", Map.get(meta, :error_class))
          |> maybe_put("arguments", bound_value(Map.get(meta, :arguments)))
          |> maybe_put("output_preview", bound_text(Map.get(meta, :output_preview)))

        append(path, record)

      _ ->
        :ok
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_to_string(nil), do: nil
  defp maybe_to_string(v) when is_binary(v), do: v
  defp maybe_to_string(v) when is_atom(v), do: Atom.to_string(v)
  defp maybe_to_string(v), do: inspect(v)

  defp bound_value(nil), do: nil

  defp bound_value(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, bound_text(v)}
      {k, v} -> {k, v}
    end)
  end

  defp bound_value(other), do: bound_text(inspect(other, limit: 20, printable_limit: 256))

  defp bound_text(nil), do: nil

  defp bound_text(text) when is_binary(text) do
    if byte_size(text) <= @max_preview_bytes do
      text
    else
      # Preserve valid UTF-8 boundary when truncating.
      text
      |> String.slice(0, @max_preview_bytes)
      |> then(&(&1 <> "...[truncated]"))
    end
  end

  defp bound_text(other), do: bound_text(inspect(other, limit: 20, printable_limit: 256))
end
