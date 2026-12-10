defmodule GoodBase.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias GoodBase.Authorization.Catalog

  @impl true
  def start(_type, _args) do
    Logger.add_handlers(:goodbase)
    Catalog.validate!()
    # After the permission catalog: kinds may name a permission.
    GoodBase.Notifications.Catalog.validate!()
    GoodBase.EmailTemplates.Catalog.validate!()
    # After the permission catalog: a page type names its permission.
    GoodBase.Views.Catalog.validate!()
    GoodBase.DebugLog.register(capture: [GoodBase.EmailTemplates.fallback_event()])

    children =
      [GoodBase.Repo] ++
        GoodBase.DebugLog.Supervisor.children() ++
        [
          {DNSCluster, query: Application.get_env(:goodbase, :dns_cluster_query) || :ignore},
          {Phoenix.PubSub, name: GoodBase.PubSub}
        ] ++ GoodBase.MCP.children() ++ pgflow_children()

    Supervisor.start_link(children, strategy: :one_for_one, name: GoodBase.Supervisor)
  end

  defp pgflow_children do
    case Application.get_env(:goodbase, PgFlow) do
      opts when is_list(opts) -> [{PgFlow, opts}]
      _other -> []
    end
  end
end
