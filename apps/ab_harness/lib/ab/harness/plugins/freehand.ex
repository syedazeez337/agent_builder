defmodule AB.Harness.Plugins.FreeHand do
  @moduledoc """
  Optional external worker-engine plugin for Microsoft FreeHand
  (`https://github.com/microsoft/FreeHand`, `freehand-ai`).

  Runs `freehand --provider openai-chat --api-base <base> --model <model>
  --api-key-env OPENROUTER_API_KEY -p <task> --json` via `AB.Process` (no shell
  strings) and parses its JSONL event stream into normalized `AB.Harness.Event`s
  and a schema-valid `AB.Harness.Result`.
  """

  @behaviour AB.Harness.Plugin

  alias AB.Harness.{Brief, Event, External, Plugin}

  @default_cmd "freehand"
  @min_version "0.1.0"
  @default_api_base "https://openrouter.ai/api/v1"
  @default_api_key_env "OPENROUTER_API_KEY"

  @impl true
  def id, do: "ms_freehand"

  @impl true
  def capabilities do
    %Plugin.Capabilities{
      external?: true,
      streaming?: true,
      modes: [:build, :review, :plan],
      resume?: false,
      structured_output?: true
    }
  end

  @impl true
  def discover(opts \\ []) do
    External.discover(__MODULE__, @default_cmd, @min_version, opts)
  end

  @impl true
  def execute(%Brief{} = brief, opts \\ []) do
    External.run(id(), brief, @default_cmd, build_args(brief), &parse_line/2, opts)
  end

  @doc "Builds the argument list for `freehand` (no shell strings)."
  @spec build_args(Brief.t()) :: [String.t()]
  def build_args(%Brief{} = brief) do
    provider = Map.get(brief.config, :provider_name, "openai-chat")
    api_base = Map.get(brief.config, :api_base, @default_api_base)
    api_key_env = Map.get(brief.config, :api_key_env, @default_api_key_env)

    base = [
      "--provider",
      provider,
      "--api-base",
      api_base,
      "--api-key-env",
      api_key_env
    ]

    base =
      case Map.get(brief.config, :model) do
        model when is_binary(model) and byte_size(model) > 0 -> base ++ ["--model", model]
        _ -> base
      end

    base ++ ["-p", brief.task, "--json"]
  end

  @doc "Pure parser for one line of `freehand --json` output."
  @spec parse_line(String.t(), External.parser_state()) :: {External.parser_state(), [Event.t()]}
  def parse_line(line, state) do
    case External.decode_json_line(line) do
      {:ok, %{"type" => "session"} = msg} ->
        sid = string_or(msg["id"], state.session_id)
        {%{state | session_id: sid}, []}

      {:ok, %{"type" => "model_call"} = msg} ->
        {state,
         [
           Event.new(:status, state.plugin, state.run_id, %{
             "type" => "step_start",
             "turn" => msg["turn"]
           })
         ]}

      {:ok, %{"type" => "text", "delta" => text}} when is_binary(text) ->
        next = External.append_text(state, text)
        {next, [Event.new(:text, state.plugin, state.run_id, %{"text" => text})]}

      {:ok, %{"type" => "tool_call"} = msg} ->
        tool = msg["name"] || msg["tool"] || "bash"

        {state,
         [
           Event.new(:tool_call, state.plugin, state.run_id, %{
             "tool" => tool,
             "status" => "completed"
           })
         ]}

      {:ok, %{"type" => "tool_result"} = msg} ->
        status = if msg["is_error"] == true, do: "error", else: "completed"

        {state,
         [
           Event.new(:tool_call, state.plugin, state.run_id, %{
             "tool" => msg["name"] || "bash",
             "status" => status
           })
         ]}

      {:ok, %{"type" => "result"} = msg} ->
        status =
          if msg["status"] in ["done", "completed", "finished"], do: :completed, else: :failed

        summary = string_or(msg["summary"], state.summary)
        usage_map = extract_usage(msg["usage"])

        next = %{
          state
          | status: status,
            summary: summary,
            usage:
              Map.take(usage_map, [
                "input_tokens",
                "output_tokens",
                "cache_read_tokens",
                "cache_write_tokens"
              ])
        }

        events =
          if map_size(usage_map) > 0 do
            [Event.new(:usage, state.plugin, state.run_id, usage_map)]
          else
            []
          end

        {next, events}

      {:ok, %{"type" => "error"} = msg} ->
        message = string_or(msg["message"] || msg["error"], "freehand execution failed")
        err = %{"code" => "freehand_error", "message" => message, "retryable" => false}

        {%{state | status: :failed, error: err},
         [Event.new(:error, state.plugin, state.run_id, %{"message" => message})]}

      {:ok, _unknown_event} ->
        {state, []}

      :error ->
        {%{state | malformed_lines: state.malformed_lines + 1}, []}
    end
  end

  defp extract_usage(%{} = usage) do
    input = usage["input_tokens"] || 0
    cached = usage["cached_tokens"] || 0
    uncached = max(input - cached, 0)

    %{}
    |> put_non_neg_int("input_tokens", uncached)
    |> put_non_neg_int("output_tokens", usage["output_tokens"])
    |> put_non_neg_int("cache_read_tokens", cached)
    |> put_non_neg_int("cache_write_tokens", usage["cache_write_tokens"])
    |> put_non_neg_float("cost_usd", usage["cost_usd"])
  end

  defp extract_usage(_), do: %{}

  defp put_non_neg_int(map, key, val) when is_integer(val) and val >= 0,
    do: Map.put(map, key, val)

  defp put_non_neg_int(map, _key, _val), do: map

  defp put_non_neg_float(map, key, val) when is_number(val) and val >= 0,
    do: Map.put(map, key, val * 1.0)

  defp put_non_neg_float(map, _key, _val), do: map

  defp string_or(val, _fallback) when is_binary(val) and byte_size(val) > 0, do: val
  defp string_or(_val, fallback), do: fallback
end
