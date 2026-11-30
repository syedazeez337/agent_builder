defmodule AB.Policy.MixProject do
  use Mix.Project

  def project do
    [
      app: :ab_policy,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:stream_data, "~> 1.2", only: :test}
      ]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end
end
