defmodule AB.Journal.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_journal,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: [
        {:ab_data, in_umbrella: true},
        {:ab_observe, in_umbrella: true},
        {:ab_platform, in_umbrella: true},
        {:telemetry, "~> 1.3", manager: :mix, override: true},
        {:stream_data, "~> 1.2", only: :test}
      ]
    ]
  end

  def application, do: [mod: {AB.Journal.Application, []}, extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]
end
