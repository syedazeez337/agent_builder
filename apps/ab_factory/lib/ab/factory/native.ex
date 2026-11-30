defmodule AB.Factory.Native do
  @moduledoc "Runs work and review briefs through the native agent engine."
  @behaviour AB.Factory.Worker

  @impl true
  @doc "Starts the native engine in the supplied directory."
  @spec start(String.t(), String.t(), keyword()) :: {:ok, String.t(), pid()} | {:error, term()}
  def start(tree, task, opts), do: AB.Agent.start(opts ++ [worktree: tree, task: task])

  @impl true
  @doc "Resumes the existing native run by ID."
  @spec resume(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def resume(id, opts), do: AB.Agent.resume(id, opts)

  @impl true
  @doc "Reads the native engine's current status."
  @spec status(String.t(), keyword()) :: {:ok, AB.Agent.status()} | {:error, term()}
  def status(id, opts), do: AB.Agent.status(id, Keyword.take(opts, [:root]))
end
