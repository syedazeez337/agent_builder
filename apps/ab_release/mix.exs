defmodule AB.Release.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_release,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {AB.Release.Application, []}
    ]
  end

  defp deps do
    [
      {:ab_desktop, in_umbrella: true},
      {:ab_factory, in_umbrella: true},
      {:ab_mcp, in_umbrella: true},
      {:ab_observe, in_umbrella: true},
      {:ab_platform, in_umbrella: true},
      {:ab_team, in_umbrella: true},
      {:ab_web, in_umbrella: true},
      {:telemetry, "~> 1.3", manager: :mix, override: true}
    ]
  end
end
