defmodule AB.Web.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_web,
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

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      mod: {AB.Web.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:ab_agent, in_umbrella: true},
      {:ab_factory, in_umbrella: true},
      {:ab_graph, in_umbrella: true},
      {:ab_http, in_umbrella: true},
      {:ab_index, in_umbrella: true},
      {:ab_observe, in_umbrella: true},
      {:ab_platform, in_umbrella: true},
      {:ab_process, in_umbrella: true},
      {:ab_source, in_umbrella: true},
      {:bandit, "~> 1.15"},
      {:plug, "~> 1.20"},
      {:phoenix, "~> 1.8"},
      {:phoenix_html, "~> 4.2"},
      {:phoenix_live_view, "~> 1.1"},
      {:floki, "~> 0.37", only: :test},
      {:telemetry, "~> 1.3", manager: :mix, override: true}
    ]
  end
end
