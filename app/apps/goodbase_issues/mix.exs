defmodule GoodBase.Issues.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_issues,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [
      mod: {GoodBase.Issues.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:goodbase, in_umbrella: true},
      {:goodbase_web, in_umbrella: true},
      {:goodissues_ex,
       github: "agoodway/goodissues_ex", ref: "d88dec847ad4caebb2b4406ea112cf60c14d34ae"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.migrate"],
      "ecto.migrate": [
        "ecto.migrate --migrations-path ../goodbase/priv/repo/migrations " <>
          "--migrations-path priv/repo/migrations"
      ],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
