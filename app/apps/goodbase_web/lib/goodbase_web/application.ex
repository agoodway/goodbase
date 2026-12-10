defmodule GoodBaseWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    GoodBase.DebugLog.register(
      handlers: [GoodBaseWeb.DebugLog.ExceptionHandler, GoodBaseWeb.DebugLog.MCPHandler]
    )

    # Refuse to serve an API route that has no access rule, as the MCP
    # supervisor refuses a tool without one.
    GoodBaseWeb.ApiAccess.validate_routes!()

    children = [
      GoodBaseWeb.Telemetry,
      # Start a worker by calling: GoodBaseWeb.Worker.start_link(arg)
      # {GoodBaseWeb.Worker, arg},
      # Start to serve requests, typically the last entry
      GoodBaseWeb.Endpoint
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
    GoodBaseWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
