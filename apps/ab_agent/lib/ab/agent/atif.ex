defmodule AB.Agent.ATIF do
  @moduledoc """
  Incremental ATIF-compatible JSONL trajectory exporter for Harbor and
  Hugging Face Harness Leaderboard auditing.

  Appends bounded, secret-redacted event lines (`session_start`, `model_turn`,
  `tool_call`, `session_end`) without crashing the agent if disk writes fail.
  """

  alias AB.Agent.Options
  alias AB.Tools.Redact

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
    _ = File.write(path, line, [:append])
    :ok
  rescue
    _ -> :ok
  end

  defp redact_values(map, secrets) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(v) -> {k, Redact.redact_string(v, secrets)}
      {k, v} when is_map(v) -> {k, redact_values(v, secrets)}
      {k, v} when is_list(v) -> {k, Enum.map(v, &redact_values(&1, secrets))}
      other -> other
    end)
  end

  defp redact_values(v, secrets) when is_binary(v), do: Redact.redact_string(v, secrets)
  defp redact_values(v, _secrets), do: v

  @doc "Builds an `on_event` callback that streams incremental ATIF records to `path`."
  @spec event_sink(String.t() | nil, String.t()) :: (term() -> :ok)
  def event_sink(nil, _session_id), do: fn _ -> :ok end
  def event_sink("", _session_id), do: fn _ -> :ok end

  def event_sink(path, session_id) when is_binary(path) do
    fn
      {:model_started, %{turn: turn, kind: kind}} ->
        append(path, %{
          "type" => "turn_start",
          "session_id" => session_id,
          "turn" => turn,
          "kind" => to_string(kind)
        })

      {:turn_usage, %{} = meta} ->
        append(path, %{
          "type" => "model_turn",
          "session_id" => session_id,
          "turn" => meta.turn,
          "stop_reason" => to_string(meta.stop_reason),
          "uncached_input_tokens" => meta.input_tokens,
          "output_tokens" => meta.output_tokens,
          "cache_read_tokens" => meta.cache_read_tokens,
          "cache_write_tokens" => meta.cache_write_tokens,
          "cost_nano_usd" => meta.cost_nano_usd
        })

      {:tool_done, %{} = meta} ->
        append(path, %{
          "type" => "tool_call",
          "session_id" => session_id,
          "call_id" => meta.id,
          "tool" => meta.tool,
          "status" => meta.status,
          "duration_ms" => meta.duration_ms
        })

      _ ->
        :ok
    end
  end
end
