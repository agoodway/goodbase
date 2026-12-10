defmodule GoodBase.Analytics.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_analytics,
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
      mod: {GoodBase.Analytics.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:goodbase, in_umbrella: true},
      {:goodbase_web, in_umbrella: true},
      {:good_analytics, github: "agoodway/goodanalytics", branch: "main"},
      # good_analytics asks for pgflow from Hex; goodbase's git checkout wins.
      {:pgflow, github: "agoodway/pgflow", branch: "main", override: true},
      # ua_inspector downloads its databases with hackney 1.x, which pins idna
      # 6.1; arbor_mcp needs idna 8 and ex_aws 2.7+ declares optional hackney 4.x
      # (goodbase uses ExAws.Request.Req, so only ua_inspector.download uses hackney).
      {:idna, "~> 8.0", override: true},
      {:hackney, "~> 1.16", override: true}
    ]
  end

  # Run from this app, `ecto.migrate` passes both paths, so goodbase's tables
  # exist before this app's migrations run. Arguments given to the alias,
  # such as `--quiet`, are appended.
  defp aliases do
    [
      setup: ["deps.get", "ua_inspector.download --force", "ecto.migrate"],
      "ecto.migrate": [
        "ecto.migrate --migrations-path ../goodbase/priv/repo/migrations " <>
          "--migrations-path priv/repo/migrations"
      ],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
