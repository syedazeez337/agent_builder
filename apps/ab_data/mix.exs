defmodule AB.Data.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_data,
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
      extra_applications: [:logger, :crypto],
      mod: {AB.Data.Application, []}
    ]
  end

  defp deps do
    [
      {:ab_platform, in_umbrella: true},
      {:jsv, "~> 0.28"},
      {:telemetry, "~> 1.3", manager: :mix, override: true},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end
end
