defmodule AB.Harness.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_harness,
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
      mod: {AB.Harness.Application, []}
    ]
  end

  defp deps do
    [
      {:ab_agent, in_umbrella: true},
      {:ab_data, in_umbrella: true},
      {:ab_factory, in_umbrella: true},
      {:ab_observe, in_umbrella: true},
      {:ab_platform, in_umbrella: true},
      {:ab_process, in_umbrella: true},
      {:ab_workspace, in_umbrella: true},
      {:telemetry, "~> 1.3", manager: :mix, override: true},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end
end
