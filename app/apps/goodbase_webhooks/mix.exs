defmodule GoodBase.Webhooks.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_webhooks,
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
      mod: {GoodBase.Webhooks.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # goodbase_web is a runtime dependency: the settings pages, API controllers
  # and route macros live in this app, so deleting it removes all of them.
  defp deps do
    [
      {:goodbase, in_umbrella: true},
      {:goodbase_web, in_umbrella: true},
      {:cloak_ecto, "~> 1.3"},
      # Products that use GoodBase.Webhooks.Inbound.Action bring their own Jido.
      {:jido_action, "~> 2.4", only: :test}
    ]
  end

  # Run from this app, `ecto.migrate` passes goodbase's path first, so the
  # tables this app's migrations reference exist first. Arguments given to the
  # alias, such as `--quiet`, are appended.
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
