defmodule Mix.Tasks.Ab.Diagnostics do
  use Mix.Task

  @shortdoc "Reports the host and runtime diagnostics"
  @moduledoc """
  Prints diagnostic checks for the current host and runtime.

      mix ab.diagnostics
      mix ab.diagnostics --json

  The command exits with status 1 when a check reports an error.
  Compile the umbrella before piping the JSON to another program. On a
  fresh build, Mix prints compiler progress while loading the task.
  """

  @requirements ["app.start"]

  alias AB.Observe.Diagnostics

  @impl Mix.Task
  @doc "Runs the built-in diagnostics and prints the report."
  @spec run([String.t()]) :: :ok
  def run(args) do
    json? =
      case args do
        [] -> false
        ["--json"] -> true
        _ -> Mix.raise("usage: mix ab.diagnostics [--json]")
      end

    report = run_quietly()

    output =
      if json?, do: JSON.encode!(Diagnostics.to_map(report)), else: Diagnostics.format(report)

    Mix.shell().info(output)
    if report.status == :error, do: Mix.raise("Diagnostics found errors.")
    :ok
  end

  defp run_quietly do
    previous = Logger.get_process_level(self())
    Logger.put_process_level(self(), :none)

    try do
      Diagnostics.run()
    after
      if previous,
        do: Logger.put_process_level(self(), previous),
        else: Logger.delete_process_level(self())
    end
  end
end
