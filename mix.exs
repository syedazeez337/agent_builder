defmodule AgentBuilder.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: [],
      aliases: aliases(),
      releases: releases()
    ]
  end

  def cli do
    [preferred_envs: [check: :test]]
  end

  defp aliases do
    [
      # One command for every check CI runs, so builders and CI agree.
      check: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "ab.audit_native",
        "test"
      ]
    ]
  end

  defp releases do
    [
      agent_builder: [
        applications: [ab_policy: :permanent],
        include_executables_for: [:unix, :windows]
      ]
    ]
  end
end
