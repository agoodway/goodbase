defmodule GoodBase.Observability.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_observability,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      test_ignore_filters: [~r"^test/fixtures/"],
      start_permanent: Mix.env() == :prod,
      deps: [
        {:goodbase, in_umbrella: true},
        {:goodbase_web, in_umbrella: true},
        {:ecto_sql, "~> 3.13"},
        {:postgrex, ">= 0.0.0"},
        {:telemetry, "~> 1.0"},
        {:telemetry_metrics, "~> 1.0"}
      ]
    ]
  end
end
