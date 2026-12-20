# The HTTP tests (pages, API, MCP) need the endpoint running.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
GoodBase.TestEnv.isolate_host_plugins()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the webhooks feature (as a product turning webhooks on does) and the
# fixture feature MCPCase's fixture server needs. The umbrella runs every
# app's tests in one VM, so add each only once.
config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(config, :features, [])

added =
  Enum.reject(
    [
      GoodBase.Webhooks.Permissions,
      GoodBase.Webhooks.Inbound.Permissions,
      GoodBase.AuthorizationFixtures.FixtureFeature
    ],
    &(&1 in features)
  )

Application.put_env(
  :goodbase,
  GoodBase.Authorization,
  Keyword.put(config, :features, features ++ added)
)

# And the webhooks notification source, after the feature it names.
config = Application.get_env(:goodbase, GoodBase.Notifications, [])
sources = Keyword.get(config, :sources, [])

unless GoodBase.Webhooks.NotificationSource in sources do
  Application.put_env(
    :goodbase,
    GoodBase.Notifications,
    Keyword.put(config, :sources, sources ++ [GoodBase.Webhooks.NotificationSource])
  )
end

# Ensure the example webhook source is available for these tests alongside any
# sources a user app configured in config/user_app.exs.
config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks, [])
webhook_sources = Keyword.get(config, :sources, [])

unless GoodBase.Webhooks.Example in webhook_sources do
  Application.put_env(
    :goodbase_webhooks,
    GoodBase.Webhooks,
    Keyword.put(config, :sources, webhook_sources ++ [GoodBase.Webhooks.Example])
  )
end

# Ensure the example inbound handler is available for these tests alongside any
# handlers a user app configured in config/user_app.exs.
inbound_config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound, [])
inbound_handlers = Keyword.get(inbound_config, :handlers, [])

unless GoodBase.Webhooks.Inbound.Example in inbound_handlers do
  Application.put_env(
    :goodbase_webhooks,
    GoodBase.Webhooks.Inbound,
    Keyword.put(
      inbound_config,
      :handlers,
      inbound_handlers ++ [GoodBase.Webhooks.Inbound.Example]
    )
  )
end
