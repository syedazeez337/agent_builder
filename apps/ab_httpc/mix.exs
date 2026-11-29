defmodule AB.HTTPC.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_httpc,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :public_key, :ssl],
      mod: {AB.HTTPC.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:ab_data, in_umbrella: true},
      {:ab_observe, in_umbrella: true},
      {:req, "~> 0.7"},
      {:finch, "~> 0.21"},
      {:mint, "~> 1.7"},
      {:telemetry, "~> 1.3", manager: :mix, override: true},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end
end
