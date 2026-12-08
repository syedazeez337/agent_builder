defmodule AB.MCP.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_mcp,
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
      extra_applications: [:logger],
      mod: {AB.MCP.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ab_data, in_umbrella: true},
      {:ab_platform, in_umbrella: true},
      {:ab_process, in_umbrella: true},
      {:ab_httpc, in_umbrella: true},
      {:ab_http, in_umbrella: true},
      {:ab_index, in_umbrella: true},
      {:ab_tools, in_umbrella: true},
      {:ab_observe, in_umbrella: true}
    ]
  end
end
