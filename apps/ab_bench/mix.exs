defmodule AB.Bench.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_bench,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:ab_graph, in_umbrella: true},
        {:ab_platform, in_umbrella: true},
        {:telemetry, "~> 1.3", manager: :mix, override: true},
        {:stream_data, "~> 1.2", only: :test}
      ]
    ]
  end

  def application do
    [extra_applications: [:crypto, :logger], mod: {AB.Bench.Application, []}]
  end
end
