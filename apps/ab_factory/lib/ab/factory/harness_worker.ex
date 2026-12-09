defmodule AB.Factory.HarnessWorker do
  @moduledoc """
  Harness-agnostic `AB.Factory.Worker` adapter backed by `AB.Harness` (#138).

  Allows any `AB.Factory` or `AB.Team` worker/reviewer role to execute through
  any registered `AB.Harness` plugin (`"native"`, `"opencode"`, `"pi"`,
  `"ms_freehand"`, `"claude_code"`, `"codex"`, or `"agy"`).
  """

  @behaviour AB.Factory.Worker

  alias AB.Harness

  @impl true
  @spec start(String.t(), String.t(), keyword()) :: {:ok, String.t(), pid()} | {:error, term()}
  def start(tree, task, opts) when is_binary(tree) and is_binary(task) and is_list(opts) do
    harness = Keyword.get(opts, :harness, "native")
    timeout_ms = Keyword.get(opts, :timeout_ms, 300_000)
    mode = Keyword.get(opts, :brief_mode, :build)
    issue_id = Keyword.get(opts, :issue_id)

    config =
      opts
      |> Keyword.drop([:harness, :timeout_ms, :brief_mode, :issue_id])
      |> Map.new()

    brief_attrs = %{
      task: task,
      worktree: tree,
      issue_id: issue_id,
      mode: mode,
      timeout_ms: timeout_ms,
      config: config
    }

    Harness.start(harness, brief_attrs)
  end

  @impl true
  @spec resume(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def resume(id, opts) do
    case Keyword.get(opts, :harness, "native") do
      h when h in ["native", :native] -> AB.Agent.resume(id, Keyword.delete(opts, :harness))
      _ -> {:error, :resume_not_supported_by_external_harness}
    end
  end

  @impl true
  @spec status(String.t(), keyword()) :: {:ok, AB.Factory.Worker.result()} | {:error, term()}
  def status(id, _opts) do
    case Harness.status(id) do
      {:ok, %{status: :running}} -> {:ok, %{status: :running}}
      {:ok, %{status: :cancelling}} -> {:ok, %{status: :running}}
      {:error, reason} -> {:error, reason}
    end
  end
end
