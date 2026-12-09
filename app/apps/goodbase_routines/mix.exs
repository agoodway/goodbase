defmodule GoodBase.Routines.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_routines,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [
      mod: {GoodBase.Routines.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:goodbase, in_umbrella: true},
      # Tests only: GoodBaseWeb.MCPCase and the OAuth flow call tools over
      # HTTP. runtime: false keeps it out of this app's start and release.
      # (`only: :test` makes `mix deps.get` here fail in dev: phoenix's
      # :only would diverge from phoenix_live_reload's.)
      {:goodbase_web, in_umbrella: true, runtime: false},
      {:jido, "~> 2.4"},
      {:jido_action, "~> 2.4"}
    ]
  end

  # Run from this app, `ecto.migrate` passes both paths, so goodbase's tables
  # exist before this app's migrations run. Arguments given to the alias,
  # such as `--quiet`, are appended.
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
