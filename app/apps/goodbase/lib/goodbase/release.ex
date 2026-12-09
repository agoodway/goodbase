defmodule GoodBase.Release do
  @moduledoc """
  Tasks run from a release, where Mix is not available.

      bin/goodbase eval "GoodBase.Release.migrate()"

  `migrate/0` also provisions OAuth, so a deploy needs only that one command.
  Provisioning does nothing when the MCP feature is disabled.

  Migrations come from every app that lists the repo in its `:ecto_repos`
  env and has a `priv/repo/migrations` directory, so another umbrella app
  with its own tables sets `config :my_app, ecto_repos: [GoodBase.Repo]`.
  """

  alias GoodBase.Oauth.Provisioning

  @app :goodbase

  @doc "Runs pending migrations, then provisions the OAuth scopes and clients."
  @spec migrate() :: :ok
  def migrate do
    load_app()

    for repo <- repos() do
      paths = migration_paths(repo)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, paths, :up, all: true))
    end

    provision_oauth()
  end

  @doc "Rolls `repo` back to `version`."
  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()
    paths = migration_paths(repo)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, paths, :down, to: version))

    :ok
  end

  @doc """
  The migration directories for `repo`: `priv/repo/migrations` of every
  loaded app whose `:ecto_repos` env lists it, `:goodbase`'s first and the
  rest by app name. Apps without the directory are skipped.
  """
  @spec migration_paths(module()) :: [String.t()]
  def migration_paths(repo) do
    apps =
      for {app, _description, _version} <- Application.loaded_applications(),
          repo in Application.get_env(app, :ecto_repos, []),
          do: app

    {first, rest} = Enum.split_with(apps, &(&1 == @app))

    for app <- first ++ Enum.sort(rest),
        path = Path.join(:code.priv_dir(app), "repo/migrations"),
        File.dir?(path),
        do: path
  end

  @doc """
  Inserts the MCP scopes, and the shared loopback client when
  `provision_local_client` is on. Safe to run again. Does nothing when the MCP
  feature is disabled.
  """
  @spec provision_oauth() :: :ok
  def provision_oauth do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(GoodBase.Repo, fn _repo -> Provisioning.provision() end)

    case result do
      :ok -> :ok
      {:error, reason} -> raise "OAuth provisioning failed: #{reason}"
    end
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)

  # `bin/goodbase eval` loads only what the code loads, so other apps of the
  # release are loaded here for `migration_paths/1` to see their env.
  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)

    for dir <- :code.get_path(),
        file <- Path.wildcard(Path.join(to_string(dir), "*.app")) do
      file |> Path.basename(".app") |> String.to_atom() |> Application.load()
    end
  end
end
