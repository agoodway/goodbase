unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
  Code.require_file("umbrella_apps.exs", __DIR__)
end

unless Code.ensure_loaded?(GoodBase.UuidCompat) do
  Code.require_file("uuid_compat.exs", __DIR__)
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
        plt_add_apps: analysis_apps()
      ]
    ] ++ apps_opt
  end

  # Dialyxir follows :applications but skips Tango, which Integrations
  # supervises through :included_applications. Check without invoking
  # Mix.Dep.load_and_cache/0 during project/0 construction.
  defp analysis_apps do
    if tango_in_build?(__DIR__) do
      [:ex_unit, :mix, :tango]
    else
      [:ex_unit, :mix]
    end
  end

  defp tango_in_build?(root) do
    active = GoodBase.UmbrellaApps.active_apps(root)

    :goodbase_integrations in active or
      File.exists?(
        Path.join([root, "_build", to_string(Mix.env()), "lib", "tango", "ebin", "tango.app"])
      ) or
      Enum.any?(GoodBase.UmbrellaApps.active_app_paths(root), fn app_path ->
        case File.read(Path.join([root, app_path, "mix.exs"])) do
          {:ok, source} -> source =~ ~r/\{:(?:goodbase_integrations|tango)\b/
          _ -> false
        end
      end)
  end

  def cli do
    [
      preferred_envs: [check: :test, "check.static": :test, precommit: :test]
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
    external_plugin_overrides() ++
      [
        {:pgflow, github: "agoodway/pgflow", branch: "main", override: true},
        {:hackney, "~> 1.16", optional: true, override: true},
        {:idna, "~> 8.0", optional: true, override: true},

        # Required to run "mix format" on ~H/.heex files from the umbrella root
        {:phoenix_live_view, ">= 0.0.0"},

        # Code quality, run from the umbrella root across every app
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:ex_dna,
         github: "dannote/ex_dna", branch: "master", only: [:dev, :test], runtime: false},
        {:ex_slop,
         github: "dannote/ex_slop", branch: "master", only: [:dev, :test], runtime: false},
        {:doctor, "~> 0.21", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
        {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false}
      ]
  end

  # When a downstream product app is present under apps/, add its dev tools.
  # When a dependency outside the umbrella, such as a plugin package, may
  # require :goodbase or :goodbase_web, also override them onto the local
  # umbrella apps so they converge with zero manifest rewriting. Mix warns that
  # these overrides duplicate the umbrella apps, so add them only when needed.
  defp external_plugin_overrides do
    upstream = GoodBase.UmbrellaApps.upstream_apps()
    products = Enum.reject(GoodBase.UmbrellaApps.all_apps(__DIR__), &(&1 in upstream))

    if products == [] do
      []
    else
      deps_dir = Path.expand(System.get_env("MIX_DEPS_PATH") || Path.join(__DIR__, "deps"))

      manifests =
        Enum.map(products, &Path.join([__DIR__, "apps", Atom.to_string(&1), "mix.exs"]))

      overrides =
        if Enum.any?(Path.wildcard(Path.join(deps_dir, "*/mix.exs")), &requires_goodbase?/1) or
             Enum.any?(manifests, &local_deps_need_goodbase?(&1, deps_dir)) do
          [
            {:goodbase, path: "apps/goodbase", env: Mix.env(), override: true},
            {:goodbase_web, path: "apps/goodbase_web", env: Mix.env(), override: true}
          ]
        else
          []
        end

      overrides ++
        [{:phoenix_live_reload, ">= 0.0.0", only: :dev}, {:tidewave, ">= 0.0.0", only: :dev}]
    end
  end

  defp requires_goodbase?(manifest) do
    File.read!(manifest) =~ ~r/\{:goodbase(?:_web)?\s*,/
  end

  # Fetched deps are covered by requires_goodbase?/1. Treat a dependency that is
  # not fetched yet, or a path dependency without a readable mix.exs, as needing
  # the overrides so the first `mix deps.get` of a plugin converges.
  defp local_deps_need_goodbase?(manifest, deps_dir) do
    case File.read(manifest) do
      {:ok, source} ->
        ~r/\{:(\w+)\s*,([^}]*)/
        |> Regex.scan(source, capture: :all_but_first)
        |> Enum.any?(fn [name, opts] ->
          cond do
            opts =~ ~r/\bin_umbrella:\s*true/ ->
              false

            name in ["goodbase", "goodbase_web"] ->
              true

            path = Regex.run(~r/\bpath:\s*"([^"]+)"/, opts, capture: :all_but_first) ->
              path
              |> hd()
              |> Path.expand(Path.dirname(manifest))
              |> Path.join("mix.exs")
              |> local_deps_need_goodbase?(deps_dir)

            true ->
              not File.exists?(Path.join([deps_dir, name, "mix.exs"]))
          end
        end)

      {:error, _} ->
        true
    end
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
      compile: [&validate_selection/1, "compile"],
      "deps.loadpaths": [fn _ -> GoodBase.UuidCompat.precompile(__DIR__) end, "deps.loadpaths"],
      setup:
        [
          "deps.get",
          "compile",
          "ecto.setup",
          "do --app goodbase_web cmd mix assets.setup",
          "do --app goodbase_web cmd mix assets.build"
        ] ++ analytics_setup_tasks(),
      "ecto.setup": ["ecto.create", "ecto.migrate", "run apps/goodbase/priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      check: ["check.static", "test"],
      "check.static":
        [
          "compile --warnings-as-errors"
        ] ++
          if(GoodBase.UmbrellaApps.scoped?(__DIR__), do: [], else: ["deps.unlock --unused"]) ++
          [
            "format --check-formatted",
            "credo --strict",
            "doctor",
            &run_sobelow/1,
            "dialyzer"
          ],
      precommit: ["check"],
      "ecto.migrate": ["goodbase.migrate"],
      "ecto.rollback": ["goodbase.rollback"],
      "phx.server": ["goodbase.plugins.assets", "phx.server"]
    ] ++ observability_setup_alias()
  end

  # Mix only finds the tasks of selected apps, and this one selects its own app.
  defp observability_setup_alias do
    app = :goodbase_observability

    if app in GoodBase.UmbrellaApps.all_apps(__DIR__) and
         app not in GoodBase.UmbrellaApps.active_apps(__DIR__) do
      ["goodbase.observability.setup": &select_and_set_up_observability/1]
    else
      []
    end
  end

  defp select_and_set_up_observability(args) do
    {_, status} =
      System.cmd("mix", ["goodbase.observability.setup" | args],
        cd: __DIR__,
        env: [
          {"GOODBASE_APPS", "goodbase,goodbase_web,goodbase_observability"},
          {"GOODBASE_EXCLUDE_APPS", nil}
        ],
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

    if status != 0, do: exit({:shutdown, status})
  end

  defp validate_selection(_args) do
    excluded =
      GoodBase.UmbrellaApps.all_apps(__DIR__) -- GoodBase.UmbrellaApps.active_apps(__DIR__)

    if excluded != [] do
      for dep <- Mix.Dep.load_and_cache(),
          dep.app in excluded and Keyword.get(dep.opts, :in_umbrella, false) do
        Mix.raise(
          "Selected apps depend on excluded umbrella app #{dep.app}. Select both together."
        )
      end
    end
  end

  defp analytics_setup_tasks do
    if :goodbase_analytics in GoodBase.UmbrellaApps.active_apps(__DIR__) do
      ["do --app goodbase_analytics cmd mix ua_inspector.download --force"]
    else
      []
    end
  end

  defp run_sobelow(_args) do
    Enum.each(sobelow_targets(), fn args ->
      Mix.Task.rerun("sobelow", args)
    end)
  end

  defp sobelow_targets do
    __DIR__
    |> GoodBase.UmbrellaApps.active_app_paths()
    |> Enum.flat_map(fn app_path ->
      full_path = Path.join(__DIR__, app_path)

      cond do
        File.exists?(Path.join(full_path, ".sobelow-conf")) ->
          [["--root", app_path, "--config"]]

        web_app?(full_path) ->
          [["--root", app_path] ++ router_args(full_path) ++ ["--exit", "low", "--skip"]]

        true ->
          []
      end
    end)
  end

  defp router_args(full_path) do
    case Path.wildcard(Path.join(full_path, "lib/**/router.ex")) do
      [router | _] -> ["--router", Path.relative_to(router, full_path)]
      [] -> ["--no-router"]
    end
  end

  defp web_app?(full_path) do
    Path.wildcard(Path.join(full_path, "lib/**/router.ex")) != [] or
      full_path
      |> Path.join("lib/**/*_web")
      |> Path.wildcard()
      |> Enum.any?(&File.dir?/1)
  end

  defp releases do
    [
      goodbase: [
        applications: release_applications(),
        steps: [
          &validate_release/1,
          :assemble,
          &GoodBase.UuidCompat.unstage/1,
          &copy_user_runtime_config/1
        ]
      ]
    ]
  end

  defp validate_release(release) do
    excluded =
      GoodBase.UmbrellaApps.all_apps(__DIR__) -- GoodBase.UmbrellaApps.active_apps(__DIR__)

    external =
      for dep <- Mix.Dep.load_and_cache(),
          not Keyword.get(dep.opts, :in_umbrella, false),
          into: MapSet.new(),
          do: dep.app

    for app <- excluded,
        Map.has_key?(release.applications, app),
        not MapSet.member?(external, app) do
      Mix.raise("Release depends on excluded umbrella app #{app}. Select both together.")
    end

    GoodBase.UuidCompat.stage(release)
  end

  # Bundle optional config/user_app.runtime.exs alongside releases/<vsn>/runtime.exs
  # so Path.expand("user_app.runtime.exs", __DIR__) finds it at release boot.
  def copy_user_runtime_config(
        %Mix.Release{} = release,
        source \\ Path.join(__DIR__, "config/user_app.runtime.exs")
      ) do
    if File.exists?(source) do
      File.cp!(source, Path.join(release.version_path, "user_app.runtime.exs"))
    end

    release
  end

  # Include every active umbrella app (respecting user_apps.exs scoping), so
  # adding a user app or excluding an optional app needs no mix.exs edit.
  defp release_applications do
    __DIR__
    |> GoodBase.UmbrellaApps.active_apps()
    |> Enum.map(&{&1, :permanent})
  end
end
