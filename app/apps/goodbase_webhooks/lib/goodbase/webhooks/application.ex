defmodule GoodBase.Webhooks.Application do
  @moduledoc false

  use Application

  alias GoodBase.Webhooks.{Catalog, Supervisor}
  alias GoodBase.Webhooks.Inbound.Catalog, as: InboundCatalog

  @telemetry_events [
    [:goodbase_webhooks, :webhooks, :attempt, :stop],
    [:goodbase_webhooks, :inbound, :received],
    [:goodbase_webhooks, :inbound, :duplicate],
    [:goodbase_webhooks, :inbound, :challenge],
    [:goodbase_webhooks, :inbound, :rejected],
    [:goodbase_webhooks, :inbound, :attempt, :stop]
  ]

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([])
  end

  @doc false
  def prepare! do
    Catalog.validate!()
    InboundCatalog.validate!()
    GoodBase.DebugLog.register(capture: @telemetry_events)
  end
end
