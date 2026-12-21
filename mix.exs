defmodule AgentBuilder.MixProject do
  use Mix.Project

  @audit_source "rel/native_audit.ex"

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: [],
      aliases: aliases(),
      default_release: :ab_agent,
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
      # 11-app headless coding agent core release
      ab_agent: [
        applications: [
          ab_platform: :permanent,
          ab_process: :permanent,
          ab_data: :permanent,
          ab_journal: :permanent,
          ab_observe: :permanent,
          ab_httpc: :permanent,
          ab_provider: :permanent,
          ab_tools: :permanent,
          ab_workspace: :permanent,
          ab_index: :permanent,
          ab_agent: :permanent,
          ab_mcp: :none
        ],
        include_executables_for: [:unix, :windows]
      ],
      # 13-app autonomous factory release (11 agent core + ab_forge + ab_factory)
      ab_factory: [
        applications: [
          ab_platform: :permanent,
          ab_process: :permanent,
          ab_data: :permanent,
          ab_journal: :permanent,
          ab_observe: :permanent,
          ab_httpc: :permanent,
          ab_provider: :permanent,
          ab_tools: :permanent,
          ab_workspace: :permanent,
          ab_index: :permanent,
          ab_agent: :permanent,
          ab_forge: :permanent,
          ab_factory: :permanent,
          ab_mcp: :none
        ],
        include_executables_for: [:unix, :windows]
      ],
      # Full local product release: factory + LiveView console + code explorer + MCP
      ab_console: [
        applications: [
          ab_platform: :permanent,
          ab_process: :permanent,
          ab_data: :permanent,
          ab_journal: :permanent,
          ab_observe: :permanent,
          ab_httpc: :permanent,
          ab_provider: :permanent,
          ab_tools: :permanent,
          ab_workspace: :permanent,
          ab_index: :permanent,
          ab_agent: :permanent,
          ab_forge: :permanent,
          ab_factory: :permanent,
          ab_http: :permanent,
          ab_graph: :permanent,
          ab_mcp: :permanent,
          ab_web: :permanent
        ],
        include_executables_for: [:unix, :windows]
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
    allowlist = get_in(config, [:ab_platform, :native_allowlist]) || []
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
