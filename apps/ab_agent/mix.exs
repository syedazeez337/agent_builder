defmodule AB.Agent.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_agent,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:ab_data, in_umbrella: true},
        {:ab_journal, in_umbrella: true},
        {:ab_mcp, in_umbrella: true, runtime: false},
        {:ab_observe, in_umbrella: true},
        {:ab_platform, in_umbrella: true},
        {:ab_provider, in_umbrella: true},
        {:ab_tools, in_umbrella: true},
        {:stream_data, "~> 1.2", only: :test},
        {:telemetry, "~> 1.3", manager: :mix, override: true}
      ]
    ]
  end

  def application do
    [mod: {AB.Agent.Application, []}, extra_applications: [:logger]]
  end
end
