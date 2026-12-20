defmodule GoodBase.Search.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_search,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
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
        {:torus, "~> 0.7.0"}
      ]
    ]
  end

  def application, do: [mod: {GoodBase.Search.Application, []}]

  defp elixirc_paths(:prod), do: ["lib/goodbase"]
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
