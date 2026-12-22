defmodule GoodBase.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/fixtures/(plugins|surfaces)/"],
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {GoodBase.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:dns_cluster, "~> 0.2.0"},
      {:horde, "~> 0.10.0"},
      {:phoenix_pubsub, "~> 2.4"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.2"},
      {:jose, "~> 1.11"},
      {:swoosh, "~> 1.16"},
      {:gen_smtp, "~> 1.2"},
      {:req, "~> 0.5"},
      {:jido_signal, "~> 2.3.2"},
      # Keep goodbase's git checkout of pgflow winning over transitive Hex
      # requirements (e.g. good_analytics) regardless of umbrella app order.
      {:pgflow, github: "agoodway/pgflow", branch: "main", override: true},
      {:goodaudit_ex, github: "agoodway/goodaudit_ex", branch: "main"},
      {:durex, github: "agoodway/durex", branch: "main"},
      {:ecto_evolver, "~> 0.1.0"},
      {:bcrypt_elixir, "~> 3.0"},
      {:cloak, "~> 1.1"},
      {:dotenvy, "~> 1.1"},
      {:boruta, "~> 2.3.8"},
      {:arbor_mcp, "~> 2.0.0-rc.7"},
      # Reads SKILL.md frontmatter for MCP Skills (GoodBase.MCP.Skills).
      {:yamerl, "~> 0.10"},
      {:tz, "~> 0.28"},
      {:solid, "~> 1.5"},
      {:mdex, "~> 0.15"},
      {:html_sanitize_ex, "~> 1.5"},
      {:hammer, "~> 7.6"},
      {:nebulex, "~> 3.1"},
      {:nebulex_distributed, "~> 3.3"},
      {:nebulex_streams, "~> 0.2"},
      {:waffle, "~> 2.1"},
      {:waffle_ecto, "~> 0.1"},
      {:ex_aws, "~> 2.7"},
      {:ex_aws_s3, "~> 2.5"},
      {:sweet_xml, "~> 0.6"},
      # ex_aws 2.7+ declares optional hackney ~> 4.0 while goodbase uses Req
      # (ExAws.Request.Req). Keep optional hackney/idna compatible with
      # ua_inspector + arbor_mcp when goodbase_analytics is active, regardless
      # of umbrella app convergence order, without pulling hackney in on its own.
      {:hackney, "~> 1.16", optional: true, override: true},
      {:idna, "~> 8.0", optional: true, override: true},
      {:mimic, "~> 1.10", only: :test}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run #{__DIR__}/priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
