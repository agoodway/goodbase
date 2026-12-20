defmodule GoodBase.Runtime.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_runtime,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: [
        "ecto.migrate": [
          "ecto.migrate --migrations-path ../goodbase/priv/repo/migrations " <>
            "--migrations-path priv/repo/migrations"
        ],
        test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
      ],
      deps: [
        {:goodbase, in_umbrella: true},
        {:goodbase_web, in_umbrella: true},
        {:phoenix, "~> 1.8.17"},
        {:plug, "~> 1.16"},
        {:plug_crypto, "~> 2.1"},
        {:open_api_spex, "~> 3.21"},
        {:ecto_sql, "~> 3.13"},
        {:jason, "~> 1.4"},
        {:telemetry, "~> 1.2"}
      ]
    ]
  end

  def application do
    [mod: {GoodBase.Runtime.Application, []}, extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
