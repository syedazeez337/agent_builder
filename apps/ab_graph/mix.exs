defmodule AB.Graph.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_graph,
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
      extra_applications: [:logger] ++ test_applications(Mix.env()),
      mod: {AB.Graph.Application, []}
    ]
  end

  # xmerl (OTP) validates generated SVG in tests only.
  defp test_applications(:test), do: [:xmerl]
  defp test_applications(_env), do: []

  defp deps do
    [
      {:telemetry, "~> 1.3", manager: :mix, override: true},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end
end
