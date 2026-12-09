defmodule AB.Factory.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_factory,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      test_paths: if(Mix.env() == :lean, do: ["laws"], else: ["test"]),
      deps: [
        {:ab_agent, in_umbrella: true},
        {:ab_data, in_umbrella: true},
        {:ab_forge, in_umbrella: true},
        {:ab_harness, in_umbrella: true},
        {:ab_httpc, in_umbrella: true},
        {:ab_journal, in_umbrella: true},
        {:ab_observe, in_umbrella: true},
        {:ab_platform, in_umbrella: true},
        {:ab_process, in_umbrella: true},
        {:ab_provider, in_umbrella: true},
        {:ab_tools, in_umbrella: true},
        {:ab_workspace, in_umbrella: true},
        {:telemetry, "~> 1.3", manager: :mix, override: true},
        {:stream_data, "~> 1.2", only: :test},
        {:lynx, "~> 0.2", only: :lean}
      ]
    ]
  end

  def application do
    [mod: {AB.Factory.Application, []}, extra_applications: [:logger, :crypto]]
  end
end
