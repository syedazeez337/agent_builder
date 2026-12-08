defmodule AB.Agent.Subagent do
  @moduledoc """
  Lightweight read-only subagent primitive (`:explore` and `:test_runner`) for
  `ab_agent` and `ab_team` (#121).

  Dispatches noisy exploration or verbose test execution inside an isolated,
  heap-bounded task under `AB.Agent.Tasks` with a fresh context and returns a
  compact summary so the parent agent's context window and prompt prefix cache
  remain clean (B1, B8, B11, W1, W8).
  """

  @default_timeout_ms 30_000
  @default_max_summary_bytes 8_192
  @max_heap_words 8_000_000

  @explore_tools MapSet.new([
                   "read_file",
                   "search",
                   "list_files",
                   "explorer_search",
                   "explorer_component"
                 ])
  @test_runner_tools MapSet.new(["read_file", "search", "list_files", "shell"])
  @forbidden_write_tools MapSet.new([
                           "edit_file",
                           "create_file",
                           "write_file",
                           "forge_merge",
                           "forge_pr"
                         ])

  @type preset :: :explore | :test_runner
  @type runner :: (map() -> {:ok, String.t()} | {:error, term()})

  @type result :: %{
          preset: preset(),
          summary: String.t(),
          truncated?: boolean(),
          duration_ms: non_neg_integer()
        }

  @doc "Returns the strict tool allowlist for a subagent preset."
  @spec allowed_tools(preset()) :: [String.t()]
  def allowed_tools(:explore), do: @explore_tools |> MapSet.to_list() |> Enum.sort()
  def allowed_tools(:test_runner), do: @test_runner_tools |> MapSet.to_list() |> Enum.sort()

  @doc "Checks whether `tool_name` is permitted for `preset` (fail-closed)."
  @spec tool_allowed?(preset(), String.t()) :: boolean()
  def tool_allowed?(preset, tool_name) when is_binary(tool_name) do
    if MapSet.member?(@forbidden_write_tools, tool_name) do
      false
    else
      case preset do
        :explore -> MapSet.member?(@explore_tools, tool_name)
        :test_runner -> MapSet.member?(@test_runner_tools, tool_name)
        _ -> false
      end
    end
  end

  def tool_allowed?(_preset, _tool), do: false

  @doc """
  Runs a supervised read-only subagent task under `AB.Agent.Tasks`.

  ## Options
  * `:preset` - `:explore` (default) or `:test_runner`
  * `:timeout_ms` - explicit deadline (default `30_000`)
  * `:max_summary_bytes` - hard cap on returned summary bytes (default `8_192`)
  * `:runner` - 1-arity callback receiving `%{preset, prompt, allowed_tools, root}`
  * `:root` - repository root path
  """
  @spec run(String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def run(prompt, opts \\ []) when is_binary(prompt) and is_list(opts) do
    preset = Keyword.get(opts, :preset, :explore)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    max_bytes = Keyword.get(opts, :max_summary_bytes, @default_max_summary_bytes)
    runner = Keyword.fetch!(opts, :runner)
    root = Keyword.get(opts, :root, ".")

    if preset not in [:explore, :test_runner] do
      {:error, {:invalid_preset, preset}}
    else
      started = System.monotonic_time(:millisecond)

      ctx = %{
        preset: preset,
        prompt: prompt,
        allowed_tools: allowed_tools(preset),
        root: root
      }

      task =
        Task.Supervisor.async_nolink(AB.Agent.Tasks, fn ->
          Process.flag(:max_heap_size, %{
            size: @max_heap_words,
            kill: true,
            error_logger: false
          })

          Process.set_label({:ab_agent_subagent, preset})
          runner.(ctx)
        end)

      outcome =
        case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, {:ok, raw_summary}} when is_binary(raw_summary) ->
            {summary, truncated?} = truncate_bytes(raw_summary, max_bytes)
            duration_ms = max(System.monotonic_time(:millisecond) - started, 0)

            {:ok,
             %{
               preset: preset,
               summary: summary,
               truncated?: truncated?,
               duration_ms: duration_ms
             }}

          {:ok, {:error, reason}} ->
            {:error, reason}

          {:ok, other} ->
            {:error, {:invalid_subagent_result, other}}

          {:exit, reason} ->
            {:error, {:subagent_crashed, reason}}

          nil ->
            {:error, :timeout}
        end

      :telemetry.execute(
        [:ab, :agent, :subagent],
        %{duration_ms: max(System.monotonic_time(:millisecond) - started, 0)},
        %{preset: preset, outcome: if(match?({:ok, _}, outcome), do: :ok, else: :error)}
      )

      outcome
    end
  end

  defp truncate_bytes(text, max_bytes) when byte_size(text) <= max_bytes, do: {text, false}

  defp truncate_bytes(text, max_bytes) do
    {binary_part(text, 0, max_bytes), true}
  end
end
