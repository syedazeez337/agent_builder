defmodule Mix.Tasks.Ab.AuditNative do
  @shortdoc "Fails if any dependency ships native code"
  @moduledoc """
  Fails when any resolved dependency ships native code.

      mix ab.audit_native

  Dependencies approved to ship native code are listed under
  `config :ab_policy, native_allowlist: [...]`. The list is empty by design.
  See `AB.Policy.NativeAudit` for what counts as native code.
  """
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("deps.loadpaths", ["--no-deps-check"])
    allowlist = Application.get_env(:ab_policy, :native_allowlist, [])
    deps = Mix.Project.deps_paths()

    case AB.Policy.NativeAudit.scan(deps, allowlist) do
      [] ->
        # In an umbrella this includes our own apps, which keeps them pure too.
        Mix.shell().info(
          "Native-code audit passed: #{map_size(deps)} packages checked (dependencies and umbrella apps)."
        )

      findings ->
        for %{dep: dep, reason: reason} <- findings do
          Mix.shell().error("  #{dep}: #{reason}")
        end

        Mix.raise(
          "Native-code audit failed: #{length(findings)} finding(s). " <>
            "Remove the dependency or record an approved exception in native_allowlist."
        )
    end
  end
end
