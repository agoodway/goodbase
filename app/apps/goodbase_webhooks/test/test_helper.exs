# The HTTP tests (pages, API, MCP) need the endpoint running.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the webhooks feature (as a product turning webhooks on does) and the
# fixture feature MCPCase's fixture server needs. The umbrella runs every
# app's tests in one VM, so add each only once.
config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(config, :features, [])

added =
  Enum.reject(
    [GoodBase.Webhooks.Permissions, GoodBase.AuthorizationFixtures.FixtureFeature],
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
