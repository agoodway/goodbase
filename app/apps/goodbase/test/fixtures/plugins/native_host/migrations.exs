defmodule NativeMigrationCheck do
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.DataMigration.{Definition, Operations, PluginSource, Run, Runner, Store}
  alias GoodBase.{Plugins, Release, Repo}
  alias GoodBase.Plugins.Deployment

  def run(mode, scenario) do
    Application.put_env(:goodbase, :extra_data_migrations, [])
    [native] = Application.fetch_env!(:goodbase, :extra_plugins)[:consumer]
    plugin = configure(mode, native)
    install(plugin)

    try do
      Deployment.catalog!()
      raise "migration admitted without a host grant"
    rescue
      e in ArgumentError -> "invalid plugin acme.native.allowed_kinds" = e.message
    end

    install(%{plugin | allowed_kinds: [:data_migration | plugin.allowed_kinds]})
    if mode == "no_chains", do: Release.migrate()
    fingerprint = Release.check_plugins!()
    chains = Deployment.plan!().chains

    case mode do
      "chains" -> true = Map.has_key?(chains, "acme.native")
      "no_chains" -> 0 = map_size(chains)
    end

    %{definitions: [definition], digest: digest} = PluginSource.build!(Deployment.catalog!())
    %{owner: "acme.native", version: 1, module: AcmeNative.DataMigration} = definition

    intent = %{
      environment: "native",
      generation: 1,
      deployment_id: "installed",
      digest: "sha256:" <> digest,
      plugin_fingerprint: fingerprint,
      build_id: "native",
      plan_digest: digest
    }

    {:ok, :ok, _} =
      Ecto.Migrator.with_repo(Repo, fn _ ->
        if mode == "no_chains" do
          Repo.query!("CREATE SCHEMA acme_native")
          Repo.query!("CREATE TABLE acme_native.schema_version (id integer PRIMARY KEY)")
        end

        [] = rows()
        Release.Ledger.admit!(intent)
        exercise(scenario, intent, definition)
      end)

    IO.puts("Native migration #{mode} #{scenario} passed")
  end

  defp configure("chains", native), do: %{native | entry: AcmeNative.MigrationEntry}

  defp configure("no_chains", native) do
    Application.put_env(:shop, :ecto_repos, [], persistent: true)
    config = Application.fetch_env!(:goodbase, Plugins)
    Application.put_env(:goodbase, Plugins, Keyword.put(config, :admitted, []))
    native |> Map.drop([:migration, :owner]) |> Map.put(:entry, AcmeNative.NoChainEntry)
  end

  defp install(plugin), do: Application.put_env(:goodbase, :extra_plugins, consumer: [plugin])
  defp rows, do: Repo.query!("SELECT id FROM acme_native.schema_version").rows

  defp exercise("replay", intent, _) do
    {:ok, %{completed: 1}} = Runner.run_phase(:post_deploy, intent)
    [[1]] = rows()
    [%Run{status: :completed, progress: 1, token: 1} = run] = Repo.all(Run)
    {:ok, %{completed: 1}} = Runner.run_phase(:post_deploy, intent)
    [^run] = Repo.all(Run)
    [[1]] = rows()
    :ok
  end

  defp exercise("parked", intent, definition) do
    {:ok, run} = Store.ensure_run(definition, intent)
    {:ok, claim} = Store.claim(run.id, :job)
    {:ok, effect} = Store.prepare_effect(claim, "synthetic")
    {:ok, _} = Store.mark_sending(claim, effect.id)

    {:ok, %{status: :needs_review} = parked} =
      Store.park_effect(claim, effect.id, :unknown_delivery)

    installed = Application.fetch_env!(:goodbase, :extra_plugins)
    installed_config = Application.fetch_env!(:goodbase, Plugins)

    if Map.has_key?(Deployment.plan!().chains, "acme.native") do
      retained = %{
        id: "acme.native",
        app: :acme_native,
        owner: :shop,
        migration: AcmeNative.Migration,
        prefix: "acme_native",
        target: 1
      }

      config = Application.fetch_env!(:goodbase, Plugins)

      Application.put_env(
        :goodbase,
        Plugins,
        Keyword.put(config, :retained_migrations, [retained])
      )
    end

    Application.put_env(:goodbase, :extra_plugins, [])
    %{definitions: [], digest: digest} = PluginSource.build!(Deployment.catalog!())

    removed = %{
      intent
      | generation: 2,
        deployment_id: "removed",
        plan_digest: digest,
        plugin_fingerprint: Deployment.plan!().fingerprint
    }

    {:error, :invalid_history} = Runner.preflight()

    try do
      Release.Ledger.admit!(removed)
      raise "parked run was orphaned"
    rescue
      e in MatchError -> {:error, :invalid_history} = e.term
    end

    user = Repo.insert!(%User{email: "operator@example.invalid", superadmin: true})
    scope = Scope.for_user(user)

    {:error, :unresolved} =
      Operations.command(scope, run.id, parked.revision, {:retire, "ticket"})

    {:error, :invalid_checkpoint} =
      Operations.command(
        scope,
        run.id,
        parked.revision,
        {:resolve, effect.id, :confirmed, "receipt"}
      )

    removal_config = Application.fetch_env!(:goodbase, Plugins)
    Application.put_env(:goodbase, Plugins, installed_config)
    Application.put_env(:goodbase, :extra_plugins, installed)

    {:ok, resolved} =
      Operations.command(
        scope,
        run.id,
        parked.revision,
        {:resolve, effect.id, :confirmed, "receipt"}
      )

    {:ok, %{status: :retired} = retired} =
      Operations.command(scope, run.id, resolved.revision, {:retire, "ticket"})

    actor = user.id

    [%{action: "retire", actor_id: ^actor}, %{action: "confirmed", actor_id: ^actor} | _] =
      retired.history

    [[confirmation], [retirement]] =
      Repo.query!(
        "SELECT evidence_digest FROM data_migration_events WHERE actor_id = $1 ORDER BY revision",
        [Ecto.UUID.dump!(actor)]
      ).rows

    ^confirmation = Definition.digest("receipt")
    ^retirement = Definition.digest("ticket")
    Application.put_env(:goodbase, :extra_plugins, [])
    Application.put_env(:goodbase, Plugins, removal_config)
    :ok = Runner.preflight()

    %{generation: 2} = Release.Ledger.admit!(removed)
    [] = rows()
    :ok
  end
end

[_, mode, scenario] = System.argv()
Application.ensure_loaded(:goodbase)
NativeMigrationCheck.run(mode, scenario)
