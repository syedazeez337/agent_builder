defmodule AB.Agent.CLI do
  @moduledoc """
  Headless JSON entrypoint for running `AB.Agent` inside benchmark containers
  (such as Harbor) from a self-contained OTP release without Mix.
  """

  alias AB.Agent
  alias AB.Agent.{ATIF, Result}

  @native_prompt """
  You are a focused software engineering agent working inside a local repository.
  Do not narrate between tool calls. Emit tool calls directly with zero preamble or filler. Keep your final reply concise.

  Tools:
  - read_file, search: inspect files and locate symbols/paths in-process.
  - edit_file: edit an existing file using `path` + `old_string`/`new_string`, or `path` + `edits` (`[{old_string, new_string}]`) for multiple changes to one file. Omit `snapshot` unless you copied the exact tag from `read_file`. Use `create_file` for new files.
  - bash: run tests, git, and build commands in the worktree (powered by elish; pass `timeout_s` explicitly for long suites, or `background: true` + `job_id` to overlap work).

  Execution contract:
  - Issue all independent tool calls in one response (group related searches and reads together; submit independent source and test edits together; use one atomic `edits` list for multiple changes to the same file).
  - Prefer `read_file`, `search`, and `edit_file` over `bash` for reading, searching, and editing files.
  - Never download packages or create new virtualenvs when local dependencies are already installed.
  - Run focused verification (targeted test files or filters, avoiding slow or network-dependent suites) and verify the requested outcome end-to-end through the public API or CLI entrypoint with realistic inputs (not only direct unit helpers or isolated converters).
  - If verification fails, diagnose and repair it. State any remaining uncertainty honestly.
  A [meter: ...] line after each turn's tool results shows turn budget, context size, cache hit rate, tokens, cost, and elapsed time.
  """

  @freehand_prompt """
  You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, executes the tools you call, and appends their results. Nothing else is decided for you. Your goal is to complete the task as efficiently and accurately as possible.
  Do not narrate between tool calls. Emit tool calls directly with zero preamble or filler. Keep your final reply concise.

  Tool: bash (runs in the working directory; set timeout_s between 1 and 86400 seconds as needed). Combine independent inspection commands with && or pipes. Large outputs are middle-truncated with the full output saved to a file path shown in the notice. For writing files, prefer POSIX heredoc (cat << 'EOF' > path) or Python open(..., newline="\\n") to preserve original line endings.

  Your editable context is stored under {root}/transcripts/<run_id>.json; if you edit it, your version is what gets sent next. To view an image, add an {"image_url": "data:image/png;base64,..."} part to a user message.

  Before finishing, verify the requested outcome end-to-end from the user's perspective. For requests involving multiple results, check completeness. If verification fails, diagnose and repair it. State any remaining uncertainty honestly.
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
    tool_preset = Map.get(cfg, "tool_preset", "flagship")
    provider = parse_provider(Map.get(cfg, "provider", "failover"))
    worktree = Map.fetch!(cfg, "worktree")
    task = Map.fetch!(cfg, "task")
    root = Map.get(cfg, "root", "/tmp/ab_agent_home")
    output_path = Map.fetch!(cfg, "output_path")
    max_turns = parse_budget(Map.get(cfg, "max_turns", 200))
    max_tokens = parse_budget(Map.get(cfg, "max_tokens", 20_000_000))
    context_tokens = Map.get(cfg, "context_tokens")
    wall_ms = Map.get(cfg, "wall_ms", 1_800_000)
    max_output_tokens = Map.get(cfg, "max_output_tokens", 32_768)
    chunk_timeout_ms = Map.get(cfg, "chunk_timeout_ms", 120_000)
    max_retries = Map.get(cfg, "max_retries", 2)
    turn_timeout_ms = Map.get(cfg, "turn_timeout_ms", 180_000)
    shell_backend = parse_shell_backend(Map.get(cfg, "shell_backend", "elish"))
    reasoning_effort = Map.get(cfg, "reasoning_effort")
    adaptive_reasoning = Map.get(cfg, "adaptive_reasoning")
    auto_compact = Map.get(cfg, "auto_compact")
    verify_completion = Map.get(cfg, "verify_completion", true)
    trajectory_path = Map.get(cfg, "trajectory_path")
    session_label = Map.get(cfg, "session_id", "cli")

    ATIF.append(trajectory_path, %{
      "type" => "session_start",
      "session_id" => session_label,
      "mode" => Atom.to_string(mode),
      "shell_backend" => Atom.to_string(shell_backend),
      "worktree" => worktree
    })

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
      tool_preset: tool_preset,
      shell_backend: shell_backend,
      provider: provider,
      max_turns: max_turns,
      max_tokens: max_tokens,
      wall_ms: wall_ms,
      max_output_tokens: max_output_tokens,
      chunk_timeout_ms: chunk_timeout_ms,
      max_retries: max_retries,
      turn_timeout_ms: turn_timeout_ms,
      system_prompt: system_prompt,
      on_event: ATIF.event_sink(trajectory_path, session_label),
      notify: self()
    ]

    opts =
      opts
      |> maybe_put_kw(:context_tokens, context_tokens)
      |> maybe_put_kw(:adaptive_reasoning, adaptive_reasoning)
      |> maybe_put_kw(:auto_compact, auto_compact)
      |> maybe_put_kw(:verify_completion, verify_completion)

    opts =
      if is_binary(reasoning_effort) and reasoning_effort != "",
        do: Keyword.put(opts, :reasoning_effort, reasoning_effort),
        else: opts

    provider_opts =
      []
      |> maybe_put_kw(:endpoint, Map.get(cfg, "endpoint"))
      |> maybe_put_kw(:allow_reasoning_effort, Map.get(cfg, "allow_reasoning_effort", true))

    opts =
      if provider_opts != [],
        do: Keyword.put(opts, :provider_options, provider_opts),
        else: opts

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

    ATIF.append(trajectory_path, %{
      "type" => "session_end",
      "session_id" => session_label,
      "status" => payload["status"],
      "reason" => payload["reason"],
      "turns" => payload["turns"],
      "cost_usd" => payload["cost_usd"],
      "wall_ms" => payload["wall_ms"]
    })

    if Map.get(cfg, "exit_on_failure", false) and payload["status"] != "completed" do
      System.halt(1)
    end

    :ok
  end

  defp maybe_put_kw(kw, _key, nil), do: kw
  defp maybe_put_kw(kw, _key, ""), do: kw
  defp maybe_put_kw(kw, key, val), do: Keyword.put(kw, key, val)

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
      "uncached_input_tokens" => r.uncached_input_tokens,
      "output_tokens" => r.output_tokens,
      "cache_read_tokens" => r.cache_read_tokens,
      "cache_write_tokens" => r.cache_write_tokens,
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

  defp parse_budget("infinity"), do: :infinity
  defp parse_budget(nil), do: :infinity
  defp parse_budget(n) when is_integer(n), do: n
  defp parse_budget(_), do: 200

  defp parse_mode("freehand"), do: :freehand
  defp parse_mode(_), do: :native

  defp parse_shell_backend("elish_mcp"), do: :elish_mcp
  defp parse_shell_backend("fastsh"), do: :fastsh
  defp parse_shell_backend(_), do: :elish

  defp parse_provider("openai_compatible"), do: :openai_compatible
  defp parse_provider("anthropic"), do: :anthropic
  defp parse_provider("mock"), do: :mock
  defp parse_provider(_), do: :failover
end
