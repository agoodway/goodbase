defmodule GoodBase.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias GoodBase.Authorization.Catalog

  @impl true
  def start(_type, _args) do
    Catalog.validate!()
    # After the permission catalog: kinds may name a permission.
    GoodBase.Notifications.Catalog.validate!()
    GoodBase.EmailTemplates.Catalog.validate!()
    # After the permission catalog: a page type names its permission.
    GoodBase.Views.Catalog.validate!()
    GoodBase.Storage.Catalog.validate!()
    GoodBase.Settings.Catalog.validate!()
    GoodBase.DebugLog.register(capture: [GoodBase.EmailTemplates.fallback_event()])

    # The cache, debug log, and rate limiter read their settings, so they start after Settings.Cache.
    children =
      [
        GoodBase.Repo,
        {Phoenix.PubSub, name: GoodBase.PubSub},
        GoodBase.Settings.Cache,
        GoodBase.Storage.MemoryStore,
        GoodBase.Cache,
        GoodBase.DebugLog.Supervisor,
        {DNSCluster, query: Application.get_env(:goodbase, :dns_cluster_query) || :ignore}
      ] ++
        GoodBase.Horde.children() ++
        GoodBase.RateLimit.children() ++
        GoodBase.MCP.children() ++
        pgflow_children()

    Supervisor.start_link(children, strategy: :one_for_one, name: GoodBase.Supervisor)
  end

  defp pgflow_children do
    case Application.get_env(:goodbase, PgFlow) do
      opts when is_list(opts) -> [{PgFlow, opts}]
      _other -> []
    end
  end
end
