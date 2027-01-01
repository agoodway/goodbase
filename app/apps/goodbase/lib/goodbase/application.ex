defmodule GoodBase.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias GoodBase.Accounts.{Lifecycle, Metadata, PasswordPolicy, ScopeLoader}
  alias GoodBase.Audit.Sinks.Multi, as: AuditSinks
  alias GoodBase.Authorization.{Catalog, Execution, Policy}
  alias GoodBase.DataMigration.{Dispatcher, PluginSource}
  alias GoodBase.FeatureFlags.Catalog, as: FeatureFlagsCatalog
  alias GoodBase.FeatureFlags.GroupCatalog, as: FeatureFlagsGroupCatalog
  alias GoodBase.FeatureFlags.Telemetry, as: FeatureFlagsTelemetry
  alias GoodBase.Oauth.{Lifetimes, ResourceCatalog, ScopeCatalog}
  alias GoodBase.Repo.RedactedLog
  alias GoodBase.Setup.RecheckJob

  @impl true
  def start(_type, _args) do
    GoodBase.Hooks.validate!(&validate_domains!/1)
    GoodBase.Workloads.commit!(GoodBase.Plugins.catalog().selected_workloads)
    RedactedLog.attach()
    GoodBase.Features.publish!()

    GoodBase.DebugLog.register(
      capture: [
        GoodBase.Templates.fallback_event(),
        FeatureFlagsTelemetry.load_error_event(),
        RecheckJob.regressed_event()
      ]
    )

    # The cache, debug log, and rate limiter read their settings, so they start after Settings.Cache.
    children =
      [
        GoodBase.Repo,
        {Phoenix.PubSub, name: GoodBase.PubSub},
        GoodBase.Workloads.Supervisor,
        {GoodBase.Plugins.Supervisor, :infrastructure},
        GoodBase.Vault.Server,
        GoodBase.Settings.Cache,
        GoodBase.Storage.MemoryStore,
        GoodBase.Cache,
        GoodBase.DebugLog.Supervisor,
        {DNSCluster, query: Application.get_env(:goodbase, :dns_cluster_query) || :ignore}
      ] ++
        GoodBase.Horde.children() ++
        GoodBase.RateLimit.children() ++
        GoodBase.MCP.children() ++
        GoodBase.PgFlow.children() ++
        GoodBase.Plugins.Supervisor.runtime_children() ++
        Dispatcher.children()

    Supervisor.start_link(children, strategy: :one_for_one, name: GoodBase.Supervisor)
  end

  defp validate_domains!(_snapshot) do
    GoodBase.DomainExtensions.validate!(Lifecycle.hooks(), Lifecycle)
    AuditSinks.validate!()
    ScopeLoader.validate!()
    Metadata.validate!()
    PasswordPolicy.validate!()
    Catalog.validate!()
    Policy.validate!()
    Execution.validate!()
    GoodBase.Credentials.validate!()
    # After the permission catalog: kinds may name a permission.
    ScopeCatalog.validate!()
    ResourceCatalog.validate!()
    Lifetimes.validate!()
    GoodBase.Notifications.Catalog.validate!()
    PluginSource.validate_catalog!(GoodBase.Plugins.catalog())
    GoodBase.Templates.Catalog.validate!()
    # After the permission catalog: a page type names its permission.
    GoodBase.Views.Catalog.validate!()
    GoodBase.WebMCP.Registry.validate!()
    GoodBase.Storage.Catalog.validate!()
    # Before the settings catalog: auth settings include registered login methods.
    GoodBase.Auth.Catalog.validate!()
    GoodBase.Settings.Catalog.validate!()
    GoodBase.Caches.Catalog.validate!()
    FeatureFlagsGroupCatalog.validate!()
    FeatureFlagsCatalog.validate!()
  end
end
