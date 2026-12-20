defmodule GoodBase.Plugins.Deployment do
  @moduledoc "Read-only build, upgrade and release verification."
  alias GoodBase.{DomainExtensions, Hooks, Plugins, Release, Repo}
  alias GoodBase.Plugins.{History, Runtime, Schema}
  alias GoodBase.Release.Ledger
  import GoodBase.Plugins.Manifest, only: [validate!: 2]

  @doc "Builds the configured catalog independently of running account services."
  def catalog! do
    if DomainExtensions.entries(Plugins, :admitted, :extra_plugins) == [] do
      {_, catalog, _} = Plugins.prepare!(sources: [])
      catalog
    else
      Hooks.build_runtime!().plugins
    end
  end

  @doc "Checks the installed release using only packaged paths."
  def plan! do
    catalog = catalog!()
    paths = Release.migration_paths(Repo)

    owners =
      for p <- Map.values(catalog.by_id) ++ catalog.retained, p.schema, into: %{} do
        validate!(
          (p.owner in Application.fetch_env!(:goodbase, :active_apps) or
             Application.ensure_loaded(p.owner) == :ok) and Repo in Release.repos() and
            Repo in Application.get_env(p.owner, :ecto_repos, []),
          "#{p.id}.owner repo"
        )

        {p.owner, Application.app_dir(p.owner, "priv/repo/migrations")}
      end

    History.check!(catalog, paths, owners, :release)
  end

  @doc "Verifies the current prefix under the deploy lock before any down migration."
  def rollback!(plan, run) do
    serialize!(plan, fn ->
      if Repo in Release.repos(), do: Ledger.standalone!()
      verify!(plan, :preflight)
      run.()
    end)
  end

  @doc "Serializes preflight through post-migration tasks without nesting Ecto DDL transactions."
  def serialize!(_, fun) do
    if Repo in Release.repos(), do: guarded(fun), else: fun.()
  end

  defp guarded(fun) do
    {:ok, result, _} =
      Ecto.Migrator.with_repo(
        Repo,
        fn repo ->
          repo.checkout(fn -> locked(repo, fun) end, timeout: :infinity)
        end,
        pool_size: 4
      )

    result
  end

  defp locked(repo, fun) do
    %{rows: [[locked]]} =
      repo.query!("SELECT pg_try_advisory_lock(hashtext('goodbase.plugins.deploy'))")

    unless locked, do: raise("another plugin deployment is running")

    try do
      task =
        Task.async(fn ->
          try do
            {:ok, fun.()}
          catch
            kind, reason -> {:failed, kind, reason, __STACKTRACE__}
          end
        end)

      case Task.await(task, :infinity) do
        {:ok, value} -> value
        {:failed, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
      end
    after
      repo.query!("SELECT pg_advisory_unlock(hashtext('goodbase.plugins.deploy'))")
    end
  end

  @doc "Checks every applied prefix, including retained migrations."
  def verify!(%{chains: chains} = plan, mode) do
    if mode == :preflight, do: Runtime.preflight!()

    if map_size(chains) > 0 do
      {:ok, :ok, _} = Ecto.Migrator.with_repo(Repo, fn repo -> verify_repo!(repo, plan, mode) end)
    end

    plan.fingerprint
  end

  @doc "Verifies a running repository without creating the migration ledger."
  def verify_repo!(repo, plan, mode) do
    applied = ledger(repo)

    for {id, chain} <- plan.chains do
      s = chain.plugin.schema
      versions = Enum.filter(chain.versions, &Map.has_key?(applied, &1))
      n = length(versions)

      validate!(
        versions == Enum.take(chain.versions, n) and (mode == :preflight or n == s.target),
        "#{id}.migration ledger"
      )

      Schema.assert_version!(repo, s.prefix, s.label, n)
    end

    :ok
  end

  defp ledger(repo) do
    config = repo.config()
    source = Keyword.get(config, :migration_source, "schema_migrations")
    repo = Keyword.get(config, :migration_repo, repo)
    validate!(Regex.match?(~r/\A[a-zA-Z_][a-zA-Z_0-9]*\z/, source), "migration_source")

    case repo.query!("SELECT pg_catalog.to_regclass(pg_catalog.quote_ident($1::text)) IS NULL", [
           source
         ]).rows do
      [[true]] ->
        %{}

      [[false]] ->
        Map.new(repo.query!(~s(SELECT version FROM "#{source}"), []).rows, fn [version] ->
          {version, true}
        end)
    end
  end
end
