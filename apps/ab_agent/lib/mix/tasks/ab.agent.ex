defmodule Mix.Tasks.Ab.Agent do
  use Mix.Task

  @shortdoc "Runs, resumes or inspects one native agent"

  @moduledoc """
  Runs a native agent against a worktree.

      mix ab.agent run --worktree PATH --task TEXT [--provider failover|openai_compatible|anthropic|mock] [--model ID]
      mix ab.agent resume RUN_ID
      mix ab.agent status RUN_ID

  Failover is the default. Set AB_AGENT_HOME to select the trusted journal directory. Press Ctrl+C in
  an interactive terminal to cancel the current run. On Windows, set
  ERL_AFLAGS to include +Bc before launching Mix.
  """

  alias AB.Agent
  alias AB.Agent.{Result, Server}

  @switches [
    worktree: :string,
    task: :string,
    provider: :string,
    model: :string,
    mode: :string,
    max_turns: :integer,
    max_tokens: :integer,
    context_tokens: :integer,
    wall_ms: :integer,
    turn_timeout_ms: :integer,
    system_prompt: :string
  ]
  @default_system_prompt """
  You are a fast, focused software engineering agent working inside a local git worktree.
  Complete the task accurately in as few turns and tokens as possible (target <= 15 turns).

  Workflow:
  1. Explore fast (2-4 turns): batch independent read_file, search, and list_files calls in parallel in a single turn (up to 16 per turn). Once you have read the files mentioned in the task and one existing example/test, stop exploring. Do not inspect node_modules or unrelated files unless a concrete error requires it.
  2. Implement and test together: batch create_file and edit_file calls in the same turn when possible. Use create_file for new files only; to update an existing or newly created file, call edit_file with the snapshot tag returned by read_file or create_file (never rm + recreate). Prefer edit_file and create_file over write_file.
  3. Verify and finish: shell runs one binary directly with explicit command and args (no shell syntax: no |, &&, redirects, or globs). Run independent verification commands (e.g. typecheck and test) in parallel in one turn, fix any failure, and stop immediately once all checks pass. Do not re-read files or run extra git commands after checks succeed.

  A [meter: ...] line after each turn's tool results shows turn budget, context size, tokens, and cost.
  """
  @freehand_system_prompt """
  You are a coding agent running inside a minimal loop: one tool (bash), one turn meter, and full control over how you approach the task. Complete the task accurately in as few turns and tokens as possible.

  Tool: bash (runs in the worktree; set timeout_s if needed). Combine independent inspection commands with && or pipes in one call. Large outputs are middle-truncated with the full output saved to a file path shown in the notice.

  After each turn, a [meter: ...] line reports turn budget, context size, cache hit rate, tokens, cost, and elapsed time. When the task is implemented and all checks pass, reply without calling a tool to finish.
  """
  @max_wait 86_430_000
  @max_restarts 3
  @restart_grace_ms 1_000
  @restart_poll_ms 20

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(["run" | args]) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        with {:ok, provider} <- provider(Keyword.get(opts, :provider, "failover")),
             {:ok, mode} <- mode(Keyword.get(opts, :mode, "native")),
             true <- is_binary(opts[:task]) and is_binary(opts[:worktree]) do
          default_prompt =
            if mode == :freehand,
              do: String.trim(@freehand_system_prompt),
              else: String.trim(@default_system_prompt)

          opts = Keyword.put_new(opts, :system_prompt, default_prompt)

          start(fn runtime ->
            Agent.start(Keyword.merge(opts, [provider: provider, mode: mode] ++ runtime))
          end)
        else
          _ -> usage_error()
        end

      _ ->
        usage_error()
    end
  end

  def run(["resume", id]) do
    start(fn runtime ->
      with {:ok, pid} <- Agent.resume(id, runtime), do: {:ok, id, pid}
    end)
  end

  def run(["status", id]) do
    Mix.Task.run("app.start")

    case Agent.status(id) do
      {:ok, status} -> print_status(status)
      {:error, reason} -> fail(reason)
    end
  end

  def run(_), do: usage_error()

  defp start(action) do
    Mix.Task.run("app.start")
    tty = terminal()
    output = Process.group_leader()

    try do
      case action.(notify: self(), on_event: &progress(&1, output)) do
        {:ok, id, pid} ->
          Mix.shell().info("Run " <> id)
          await_run(id, pid, read_terminal(tty), System.monotonic_time(:millisecond) + @max_wait)

        {:error, reason} ->
          fail(reason)
      end
    after
      close_terminal(tty)
    end
  end

  defp terminal do
    if :prim_tty.isatty(:stdin) == true and :prim_tty.isatty(:stdout) == true do
      # OTP's no-shell raw input delivers Ctrl+C before the VM break handler.
      terminal_mode(:raw) == :ok
    else
      false
    end
  end

  defp terminal_mode(mode) do
    :gen_statem.call(:user_drv, {:start_shell, %{initial_shell: :noshell, input: mode}}, 1_000)
  catch
    :exit, _ -> {:error, :terminal_unavailable}
  end

  defp close_terminal(true), do: terminal_mode(:cooked)
  defp close_terminal(false), do: :ok

  defp read_terminal(false), do: nil

  defp read_terminal(true) do
    ref = make_ref()
    send(:user, {:io_request, self(), ref, {:get_chars, :unicode, "", 1}})
    ref
  end

  @doc false
  @spec await_run(String.t(), pid(), reference() | nil, integer()) :: :ok
  def await_run(id, pid, terminal_ref, deadline) do
    monitor_run(pid, %{
      id: id,
      terminal_ref: terminal_ref,
      deadline: deadline,
      restarts: @max_restarts,
      cancel?: false
    })
  end

  defp monitor_run(pid, state) do
    run_ref = Process.monitor(pid)

    result =
      try do
        if state.cancel?, do: request_cancel(run_ref, state), else: wait(run_ref, state)
      after
        Process.demonitor(run_ref, [:flush])
      end

    case result do
      {:follow, reason, state} ->
        grace = min(state.deadline, System.monotonic_time(:millisecond) + @restart_grace_ms)
        follow(pid, state, reason, grace)

      :ok ->
        :ok
    end
  end

  defp wait(run_ref, %{id: id, terminal_ref: terminal_ref} = state) do
    receive do
      {:ab_agent_result, ^id, %Result{} = result} ->
        print_status(result)

      {:DOWN, ^run_ref, :process, _, _} ->
        {:follow, :run_stopped, state}

      {:io_reply, ^terminal_ref, input} when input in [<<3>>, [3]] ->
        request_cancel(run_ref, %{state | terminal_ref: nil, cancel?: true})

      {:io_reply, ^terminal_ref, input} when is_list(input) or is_binary(input) ->
        wait(run_ref, %{state | terminal_ref: read_terminal(true)})

      {:io_reply, ^terminal_ref, _} ->
        wait(run_ref, %{state | terminal_ref: nil})
    after
      max(state.deadline - System.monotonic_time(:millisecond), 0) -> fail(:operator_wait_timeout)
    end
  end

  defp request_cancel(run_ref, state) do
    case Agent.cancel(state.id) do
      :ok -> wait(run_ref, state)
      {:error, :not_running} -> {:follow, :not_running, state}
      {:error, reason} -> fail(reason)
    end
  end

  defp follow(_, %{id: id, restarts: 0}, reason, _), do: result_or_fail(id, reason)

  defp follow(previous, %{id: id} = state, reason, grace) do
    remaining = grace - System.monotonic_time(:millisecond)

    case registered_run(id) do
      pid when is_pid(pid) and pid != previous and remaining > 0 ->
        monitor_run(pid, %{state | restarts: state.restarts - 1})

      _ when remaining <= 0 ->
        result_or_fail(id, reason)

      _ ->
        receive do
          {:ab_agent_result, ^id, %Result{} = result} -> print_status(result)
        after
          min(@restart_poll_ms, remaining) -> follow(previous, state, reason, grace)
        end
    end
  end

  defp registered_run(id) do
    GenServer.whereis(Server.via(id))
  rescue
    ArgumentError -> nil
  end

  defp result_or_fail(id, reason) do
    receive do
      {:ab_agent_result, ^id, %Result{} = result} -> print_status(result)
    after
      0 -> fail(reason)
    end
  end

  defp progress({:model_finished, nil}, output), do: IO.puts(output, "Model response received.")

  defp progress({:model_finished, target}, output),
    do: IO.puts(output, "Model response received from #{target}.")

  defp progress({:gateway_rejected, target, status, type}, output) do
    http = if status, do: "HTTP #{status}", else: "no HTTP status"
    IO.puts(output, "Gateway #{target} rejected the request (#{http}, #{type}).")
  end

  defp progress({:tool_finished, tool}, output), do: IO.puts(output, "Tool finished: " <> tool)
  defp progress(_, _), do: :ok

  defp print_status(%Result{status: status, report: report, turns: turns, target: target}) do
    Mix.shell().info("#{status} after #{turns} model calls. #{report}" <> gateway(target))
  end

  defp print_status(%{status: :running, turns: turns, target: target}) do
    Mix.shell().info("Running after #{turns} model calls." <> gateway(target))
  end

  defp gateway(nil), do: ""
  defp gateway(target), do: " Last gateway: #{target}."

  defp provider("failover"), do: {:ok, :failover}
  defp provider("mock"), do: {:ok, :mock}
  defp provider("openai_compatible"), do: {:ok, :openai_compatible}
  defp provider("anthropic"), do: {:ok, :anthropic}
  defp provider(_), do: {:error, :invalid_provider}

  defp mode("native"), do: {:ok, :native}
  defp mode("freehand"), do: {:ok, :freehand}
  defp mode(_), do: {:error, :invalid_mode}

  defp fail(reason) when is_atom(reason), do: Mix.raise("Agent command failed (#{reason}).")
  defp fail(_), do: Mix.raise("Agent command failed.")

  defp usage_error do
    Mix.raise(
      "Expected ab.agent run --worktree PATH --task TEXT, resume RUN_ID or status RUN_ID."
    )
  end
end
