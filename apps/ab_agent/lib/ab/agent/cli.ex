defmodule AB.Agent.CLI do
  @moduledoc """
  Headless JSON entrypoint for running `AB.Agent` inside benchmark containers
  (such as Harbor) from a self-contained OTP release without Mix.
  """

  alias AB.Agent
  alias AB.Agent.Result

  @native_prompt """
  You are a fast, focused software engineering agent working inside a local directory.
  Complete the task accurately in as few turns and tokens as possible.

  Workflow:
  1. Explore fast (2-4 turns): batch independent read_file, search, and list_files calls in parallel in a single turn (up to 16 per turn). Use start_line/end_line when inspecting large files.
  2. Implement cleanly: batch independent edits and file creations in one turn (up to 16 calls per turn). Use create_file for new files and edit_file with the snapshot tag from read_file for existing files, passing multiple edits to the same file in edit_file's edits array in one call.
  3. Verify and finish: shell runs one binary directly with explicit command and args (no shell syntax: no |, &&, redirects, or globs). Use shell's optional then array to chain dependent sequential commands (stops on first non-zero exit) in one turn, use output_mode ("tail" or "head_tail") and filter for noisy output, and pass timeout_ms for slow builds or tests. Stop immediately once checks pass.

  A [meter: ...] line after each turn's tool results shows turn budget, context size, cache hit rate, tokens, cost, and elapsed time.
  """

  @freehand_prompt """
  You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, executes the tools you call, and appends their results. Nothing else is decided for you. How you approach the task, how you use your context, and so on are all yours to manage. We do not restrict how you complete the task; your goal is to complete it as efficiently and accurately as possible, giving it your best effort.

  Tool: bash (runs in the working directory; set timeout_s between 1 and 86400 seconds as needed). Combine independent inspection commands with && or pipes. Large outputs are middle-truncated with the full output saved to a file path shown in the notice.

  Your editable context is stored under {root}/transcripts/<run_id>.json; if you edit it, your version is what gets sent next. To view an image, add an {"image_url": "data:image/png;base64,..."} part to a user message.

  After each turn, a [meter: ...] line reports turn budget, context size, cache hit rate, tokens, cost, and elapsed time. When the task is done, reply without calling a tool: that reply ends the task, so say what was produced and where.
  """

  @doc "Returns the default system prompt for `:native` or `:freehand` mode."
  @spec default_system_prompt(atom()) :: String.t()
  def default_system_prompt(:freehand), do: @freehand_prompt
  def default_system_prompt(_), do: @native_prompt

  @doc """
  Runs one agent session configured by the JSON file at `config_path` and writes
  the summary JSON to `config["output_path"]`.
  """
  @spec run_json(String.t()) :: :ok
  def run_json(config_path) when is_binary(config_path) do
    {:ok, _} = Application.ensure_all_started(:ab_agent)
    cfg = config_path |> File.read!() |> JSON.decode!()
    mode = parse_mode(Map.get(cfg, "mode", "native"))
    provider = parse_provider(Map.get(cfg, "provider", "failover"))
    worktree = Map.fetch!(cfg, "worktree")
    task = Map.fetch!(cfg, "task")
    root = Map.get(cfg, "root", "/tmp/ab_agent_home")
    output_path = Map.fetch!(cfg, "output_path")
    max_turns = Map.get(cfg, "max_turns", 100)
    max_tokens = Map.get(cfg, "max_tokens", 4_000_000)
    wall_ms = Map.get(cfg, "wall_ms", 1_800_000)
    max_output_tokens = Map.get(cfg, "max_output_tokens", 32_768)
    chunk_timeout_ms = Map.get(cfg, "chunk_timeout_ms", 120_000)
    max_retries = Map.get(cfg, "max_retries", 2)
    turn_timeout_ms = Map.get(cfg, "turn_timeout_ms", 180_000)

    default_prompt =
      if mode == :freehand,
        do: String.replace(String.trim(@freehand_prompt), "{root}", root),
        else: String.trim(@native_prompt)

    system_prompt = Map.get(cfg, "system_prompt") || default_prompt

    opts = [
      root: root,
      worktree: worktree,
      task: task,
      mode: mode,
      provider: provider,
      max_turns: max_turns,
      max_tokens: max_tokens,
      wall_ms: wall_ms,
      max_output_tokens: max_output_tokens,
      chunk_timeout_ms: chunk_timeout_ms,
      max_retries: max_retries,
      turn_timeout_ms: turn_timeout_ms,
      system_prompt: system_prompt,
      notify: self()
    ]

    opts =
      case Map.get(cfg, "model") do
        m when is_binary(m) and m != "" and provider != :failover -> Keyword.put(opts, :model, m)
        _ -> opts
      end

    start_ms = System.monotonic_time(:millisecond)

    payload =
      case Agent.start(opts) do
        {:ok, id, pid} ->
          ref = Process.monitor(pid)

          res =
            receive do
              {:ab_agent_result, ^id, %Result{} = r} -> r
              {:DOWN, ^ref, :process, _, reason} -> {:down, reason}
            after
              wall_ms + 30_000 -> {:error, :timeout}
            end

          wall = System.monotonic_time(:millisecond) - start_ms
          format_result(id, mode, res, wall)

        {:error, reason} ->
          %{
            "status" => "failed",
            "reason" => inspect(reason),
            "mode" => Atom.to_string(mode),
            "turns" => 0,
            "tokens" => 0,
            "cost_usd" => nil,
            "wall_ms" => System.monotonic_time(:millisecond) - start_ms
          }
      end

    File.mkdir_p!(Path.dirname(output_path))
    File.write!(output_path, JSON.encode!(payload))
    :ok
  end

  defp format_result(id, mode, %Result{} = r, wall_ms) do
    cost_usd =
      if is_integer(r.cost_nano_usd),
        do: Float.round(r.cost_nano_usd / 1_000_000_000, 8),
        else: nil

    %{
      "run_id" => id,
      "mode" => Atom.to_string(mode),
      "status" => Atom.to_string(r.status),
      "reason" => inspect(r.reason),
      "report" => r.report,
      "turns" => r.turns,
      "tokens" => r.tokens,
      "input_tokens" => r.input_tokens,
      "cache_read_tokens" => r.cache_read_tokens,
      "cost_nano_usd" => r.cost_nano_usd,
      "cost_usd" => cost_usd,
      "target" => r.target,
      "wall_ms" => wall_ms
    }
  end

  defp format_result(id, mode, other, wall_ms) do
    %{
      "run_id" => id,
      "mode" => Atom.to_string(mode),
      "status" => "failed",
      "reason" => inspect(other),
      "turns" => 0,
      "tokens" => 0,
      "cost_usd" => nil,
      "wall_ms" => wall_ms
    }
  end

  defp parse_mode("freehand"), do: :freehand
  defp parse_mode(_), do: :native

  defp parse_provider("openai_compatible"), do: :openai_compatible
  defp parse_provider("anthropic"), do: :anthropic
  defp parse_provider("mock"), do: :mock
  defp parse_provider(_), do: :failover
end
