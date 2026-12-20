defmodule GoodBaseWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @behaviour GoodBase.Workloads.Source

  alias GoodBase.AccountProfiles.Catalog
  alias GoodBaseWeb.Endpoint

  @impl true
  def workloads, do: [:goodbase_web]

  @impl true
  def start(_type, _args) do
    GoodBase.DebugLog.register(
      handlers: [GoodBaseWeb.DebugLog.ExceptionHandler, GoodBaseWeb.DebugLog.MCPHandler]
    )

    # Refuse to serve an API route that has no access rule, as the MCP
    # supervisor refuses a tool without one.
    GoodBaseWeb.PluginEndpoint.boot!()
    GoodBaseWeb.Dashboard.validate_config!()
    GoodBaseWeb.CommandPalette.validate!()
    GoodBaseWeb.ApiAccess.validate_routes!()
    Catalog.definitions()
    GoodBaseWeb.RouterRegistry.routers(:public_browser_router, :extra_public_browser_routers)

    # Phoenix merges application config over child options. Keep the endpoint
    # for URLs and broadcasts, but suppress both HTTP and HTTPS listeners.
    unless GoodBase.Workloads.enabled?(:goodbase_web) do
      config = Application.fetch_env!(:goodbase_web, Endpoint)
      Application.put_env(:goodbase_web, Endpoint, Keyword.put(config, :server, false))
    end

    children = [
      GoodBaseWeb.Telemetry,
      {Task.Supervisor, name: GoodBaseWeb.CommandPalette.TaskSupervisor},
      Endpoint,
      GoodBaseWeb.OauthDisconnects,
      GoodBase.Plugins.Supervisor.web_child()
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: GoodBaseWeb.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    Endpoint.config_change(changed, removed)
    :ok
  end
end
