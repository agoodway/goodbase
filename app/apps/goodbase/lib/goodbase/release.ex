defmodule GoodBase.Release do
  @moduledoc """
  Tasks run from a release, where Mix is not available.

      bin/goodbase eval "GoodBase.Release.migrate()"

  `migrate/0` also provisions OAuth, so a deploy needs only that one command.
  Provisioning does nothing when the MCP feature is disabled.
  """

  alias GoodBase.Oauth.Provisioning

  @app :goodbase

  @doc "Runs pending migrations, then provisions the OAuth scopes and clients."
  @spec migrate() :: :ok
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    provision_oauth()
  end

  @doc "Rolls `repo` back to `version`."
  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
    :ok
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

  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
