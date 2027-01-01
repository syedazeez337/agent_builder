defmodule AB.Agent.CLI do
  @moduledoc """
  Headless JSON entrypoint for running `AB.Agent` inside benchmark containers
  (such as Harbor) from a self-contained OTP release without Mix.
  """

  alias AB.Agent
  alias AB.Agent.{ATIF, Result, Server}

  @max_restarts 3
  @restart_grace_ms 2_000
  @restart_poll_ms 50

  @native_prompt """
  You are a focused software engineering agent working inside a local repository.
  Do not narrate between tool calls. Emit tool calls directly with zero preamble or filler. Keep your final reply concise.

  Tools:
  - read_file, search: inspect files and locate symbols/paths in-process.
  - edit_file: edit an existing file using `path` + `old_string`/`new_string`, or `path` + `edits` (`[{old_string, new_string}]`) for multiple changes to one file. Omit `snapshot` unless you copied the exact tag from `read_file`. Use `create_file` for new files.
  - bash: run tests, git, and build commands in the worktree (powered by elish; pass `timeout_s` explicitly for long suites, or `background: true` + `job_id` to overlap work).

  Execution contract:
  - Issue all independent tool calls in one response (group related searches and reads together; submit independent source and test edits together; use one atomic `edits` list for multiple changes to the same file).
  - Prefer `read_file`, `search`, and `edit_file` over `bash` for reading, searching, and editing files. For large or structured data files (logs, G-code, FASTA, binary/tabular dumps), write a concise script to parse and inspect them rather than paging manually with repeated `sed`/`read_file` calls.
  - Never download packages or create new virtualenvs when local dependencies are already installed.
  - Before finishing, verify every explicit specification requirement end-to-end through the real public API, CLI, or service surface: exact output file paths and build targets, flexible/default API argument handling (omitted optional arguments and standard positional calls), exact clean-input/formatting preservation when transforming or filtering content, and adversarial/boundary edge cases.
  - Watch the remaining time in `[meter: ...]` and ensure all required deliverable files are written and verified well before the deadline.
  - If verification fails, diagnose and repair it. State any remaining uncertainty honestly.
  A [meter: ...] line after each turn's tool results shows turn budget, context size, cache hit rate, tokens, cost, elapsed time, and remaining time.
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
    completion_mode = Map.get(cfg, "completion_mode")
    adversarial_audit = Map.get(cfg, "adversarial_audit", false)
    completion_max_nudges = Map.get(cfg, "completion_max_nudges")
    independent_review = Map.get(cfg, "independent_review", false)
    critic_model = Map.get(cfg, "critic_model")
    critic_mode = Map.get(cfg, "critic_mode")
    critic_max_rounds = Map.get(cfg, "critic_max_rounds")
    trajectory_path = Map.get(cfg, "trajectory_path")
    session_label = Map.get(cfg, "session_id", "cli")

    ATIF.append(trajectory_path, %{
      "type" => "session_start",
      "session_id" => session_label,
      "mode" => Atom.to_string(mode),
      "shell_backend" => Atom.to_string(shell_backend),
      "worktree" => worktree,
      "reasoning_effort" => reasoning_effort,
      "verify_completion" => verify_completion,
      "completion_mode" => completion_mode || "user_recheck_early",
      "adversarial_audit" => adversarial_audit,
      "independent_review" => independent_review,
      "critic_model" => critic_model,
      "critic_mode" => critic_mode,
      "auto_compact" => auto_compact,
      "context_tokens" => context_tokens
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
      |> maybe_put_kw(:completion_mode, completion_mode)
      |> maybe_put_kw(:adversarial_audit, adversarial_audit)
      |> maybe_put_kw(:completion_max_nudges, completion_max_nudges)
      |> maybe_put_kw(:independent_review, independent_review)
      |> maybe_put_kw(:critic_model, critic_model)
      |> maybe_put_kw(:critic_mode, critic_mode)
      |> maybe_put_kw(:critic_max_rounds, critic_max_rounds)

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
    wait_deadline = start_ms + wall_ms + 30_000

    payload =
      case Agent.start(opts) do
        {:ok, id, pid} ->
          res = await_run(id, pid, wait_deadline, @max_restarts)
          wall = System.monotonic_time(:millisecond) - start_ms
          format_result(id, mode, res, wall, trajectory_path)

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

  defp await_run(id, pid, deadline, restarts) do
    ref = Process.monitor(pid)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    outcome =
      try do
        receive do
          {:ab_agent_result, ^id, %Result{} = r} -> {:done, r}
          {:DOWN, ^ref, :process, _, reason} -> {:down, reason}
        after
          remaining -> {:done, {:error, :timeout}}
        end
      after
        Process.demonitor(ref, [:flush])
      end

    case outcome do
      {:done, res} ->
        res

      {:down, reason} when restarts > 0 ->
        grace = min(deadline, System.monotonic_time(:millisecond) + @restart_grace_ms)
        follow_restart(id, pid, deadline, restarts, reason, grace)

      {:down, reason} ->
        {:down, reason}
    end
  end

  defp follow_restart(id, previous, deadline, restarts, reason, grace) do
    remaining = grace - System.monotonic_time(:millisecond)

    case registered_run(id) do
      pid when is_pid(pid) and pid != previous and remaining > 0 ->
        await_run(id, pid, deadline, restarts - 1)

      _ when remaining <= 0 ->
        receive do
          {:ab_agent_result, ^id, %Result{} = r} -> r
        after
          0 -> {:down, reason}
        end

      _ ->
        receive do
          {:ab_agent_result, ^id, %Result{} = r} -> r
        after
          min(@restart_poll_ms, remaining) ->
            follow_restart(id, previous, deadline, restarts, reason, grace)
        end
    end
  end

  defp registered_run(id) do
    GenServer.whereis(Server.via(id))
  rescue
    _ -> nil
  end

  defp format_result(id, mode, %Result{} = r, wall_ms, _trajectory_path) do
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

  defp format_result(id, mode, other, wall_ms, trajectory_path) do
    partial = recover_partial_metrics(trajectory_path)

    %{
      "run_id" => id,
      "mode" => Atom.to_string(mode),
      "status" => "failed",
      "reason" => inspect(other),
      "turns" => partial.turns,
      "tokens" => partial.input_tokens + partial.output_tokens,
      "input_tokens" => partial.input_tokens,
      "uncached_input_tokens" => partial.uncached_input_tokens,
      "output_tokens" => partial.output_tokens,
      "cache_read_tokens" => partial.cache_read_tokens,
      "cost_nano_usd" => partial.cost_nano_usd,
      "cost_usd" =>
        if(partial.cost_nano_usd > 0,
          do: Float.round(partial.cost_nano_usd / 1_000_000_000, 8),
          else: nil
        ),
      "wall_ms" => wall_ms
    }
  end

  defp recover_partial_metrics(path) when is_binary(path) do
    zero = %{
      turns: 0,
      input_tokens: 0,
      uncached_input_tokens: 0,
      output_tokens: 0,
      cache_read_tokens: 0,
      cost_nano_usd: 0
    }

    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.reduce(zero, fn line, acc ->
          case JSON.decode(line) do
            {:ok, %{"type" => "model_turn"} = ev} ->
              unc = ev["uncached_input_tokens"] || 0
              cac = ev["cache_read_tokens"] || 0
              out = ev["output_tokens"] || 0
              cost = ev["cost_nano_usd"] || 0

              %{
                turns: acc.turns + 1,
                input_tokens: acc.input_tokens + unc + cac,
                uncached_input_tokens: acc.uncached_input_tokens + unc,
                output_tokens: acc.output_tokens + out,
                cache_read_tokens: acc.cache_read_tokens + cac,
                cost_nano_usd: acc.cost_nano_usd + cost
              }

            _ ->
              acc
          end
        end)

      _ ->
        zero
    end
  end

  defp recover_partial_metrics(_),
    do: %{
      turns: 0,
      input_tokens: 0,
      uncached_input_tokens: 0,
      output_tokens: 0,
      cache_read_tokens: 0,
      cost_nano_usd: 0
    }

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
