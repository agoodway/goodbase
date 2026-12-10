unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
  Code.require_file("umbrella_apps.exs", __DIR__)
end

defmodule GoodBase.Umbrella.MixProject do
  use Mix.Project

  def project do
    apps_opt =
      if GoodBase.UmbrellaApps.scoped?(__DIR__) do
        [apps: GoodBase.UmbrellaApps.active_apps(__DIR__)]
      else
        []
      end

    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      listeners: [Phoenix.CodeReloader],
      dialyzer: [
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:ex_unit, :mix]
      ]
    ] ++ apps_opt
  end

  def cli do
    [
      preferred_envs: [check: :test, precommit: :test]
    ]
  end

  # Dependencies can be Hex packages:
  #
  #   {:mydep, "~> 0.3.0"}
  #
  # Or git/path repositories:
  #
  #   {:mydep, git: "https://github.com/elixir-lang/mydep.git", tag: "0.1.0"}
  #
  # Type "mix help deps" for more examples and options.
  #
  # Dependencies listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp deps do
    [
      # Required to run "mix format" on ~H/.heex files from the umbrella root
      {:phoenix_live_view, ">= 0.0.0"},

      # Code quality, run from the umbrella root across every app
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_dna, github: "dannote/ex_dna", branch: "master", only: [:dev, :test], runtime: false},
      {:ex_slop,
       github: "dannote/ex_slop", branch: "master", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.21", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  #
  # Aliases listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp aliases do
    [
      # Fetch, compile, and run database setup at the umbrella root so every
      # app's migrations and feature modules (Authorization, Notifications,
      # EmailTemplates) are on the code path during migrate and seed, then
      # build web assets.
      setup: [
        "deps.get",
        "compile",
        "ecto.setup",
        "cmd --app goodbase_web mix assets.setup",
        "cmd --app goodbase_web mix assets.build"
      ],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run apps/goodbase/priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      check:
        [
          "compile --warnings-as-errors"
        ] ++
          if(GoodBase.UmbrellaApps.scoped?(__DIR__), do: [], else: ["deps.unlock --unused"]) ++
          [
            "format --check-formatted",
            "credo --strict",
            "doctor",
            "sobelow --root apps/goodbase_web --config",
            "dialyzer",
            "test"
          ],
      precommit: ["check"],
      "ecto.migrate": ["ecto.migrate" <> migrations_paths()],
      "ecto.rollback": ["ecto.rollback" <> migrations_paths()]
    ]
  end

  # Every active app's migrations run on GoodBase.Repo, in timestamp order.
  # Without these paths, Ecto only reads the repo's own app's directory.
  defp migrations_paths do
    __DIR__
    |> GoodBase.UmbrellaApps.active_app_paths()
    |> Enum.map(&Path.join(&1, "priv/repo/migrations"))
    |> Enum.filter(&File.dir?/1)
    |> Enum.map_join(&" --migrations-path #{&1}")
  end

  defp releases do
    [
      goodbase: [
        applications: release_applications()
      ]
    ]
  end

  # Include every active umbrella app (respecting user_apps.exs scoping), so
  # adding a user app or excluding an optional app needs no mix.exs edit.
  defp release_applications do
    __DIR__
    |> GoodBase.UmbrellaApps.active_apps()
    |> Enum.map(&{&1, :permanent})
  end
end
