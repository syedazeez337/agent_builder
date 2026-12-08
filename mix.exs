defmodule AgentBuilder.MixProject do
  use Mix.Project

  @audit_source "apps/ab_policy/lib/ab/policy/native_audit.ex"

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: [],
      aliases: aliases(),
      default_release: :agent_builder,
      releases: releases()
    ]
  end

  def cli do
    [preferred_envs: [check: :test, "test.lean": :lean]]
  end

  defp aliases do
    [
      # Runs on a clean checkout right after `mix deps.get`, before anything compiles,
      # and covers the dependencies of every environment.
      "ab.audit_native": &audit_native/1,
      # Kernel-checked Lean 4 proofs via Lynx (requires elan / lake in PATH).
      "test.lean": &run_lean_tests/1,
      # One command for every check CI runs, so builders and CI agree.
      check: [
        "format --check-formatted",
        "ab.audit_native",
        "compile --warnings-as-errors",
        "test"
      ]
    ]
  end

  defp releases do
    [
      agent_builder: [
        applications: [ab_policy: :permanent],
        include_executables_for: [:unix, :windows]
      ],
      ab_agent: [
        applications: [ab_agent: :permanent],
        include_executables_for: [:unix]
      ]
    ]
  end

  defp run_lean_tests(args) do
    System.put_env("MIX_ENV", "lean")
    Mix.Task.run("do", ["--app", "ab_factory", "test" | args])
  end

  defp audit_native(_args) do
    if Code.ensure_loaded?(AB.Policy.NativeAudit) do
      run_audit()
    else
      Code.require_file(@audit_source, __DIR__)

      try do
        run_audit()
      after
        # Unload the source-loaded copy so the later compile step does not warn
        # about redefining it.
        :code.delete(AB.Policy.NativeAudit)
        :code.purge(AB.Policy.NativeAudit)
        Code.unrequire_files([Path.expand(@audit_source, __DIR__)])
      end
    end
  end

  defp run_audit do
    config = Config.Reader.read!(Path.join(__DIR__, "config/config.exs"), env: Mix.env())
    allowlist = get_in(config, [:ab_policy, :native_allowlist]) || []
    project = Mix.Project.config()

    findings =
      AB.Policy.NativeAudit.audit_project(
        deps_path: Mix.Project.deps_path(),
        lockfile: Path.expand(project[:lockfile] || "mix.lock", __DIR__),
        apps_path: Path.expand(project[:apps_path], __DIR__),
        resolved: Mix.Project.deps_paths(),
        allowlist: allowlist
      )

    case findings do
      [] ->
        Mix.shell().info(
          "Native-code audit passed (dependencies of every environment and umbrella apps)."
        )

      findings ->
        for %{package: package, reason: reason} <- findings do
          Mix.shell().error("  #{package}: #{reason}")
        end

        Mix.raise(
          "Native-code audit failed: #{length(findings)} finding(s). " <>
            "Remove the package or record an approved exception in native_allowlist."
        )
    end
  end
end
