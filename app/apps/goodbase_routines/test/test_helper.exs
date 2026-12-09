# A compile-time dependency only, so start it for the HTTP tests.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the routines feature (as a product turning routines on does) and the
# fixture feature MCPCase's fixture server needs. The umbrella runs every
# app's tests in one VM, so add each only once.
config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(config, :features, [])

added =
  Enum.reject(
    [GoodBase.Routines.Permissions, GoodBase.AuthorizationFixtures.FixtureFeature],
    &(&1 in features)
  )

Application.put_env(
  :goodbase,
  GoodBase.Authorization,
  Keyword.put(config, :features, features ++ added)
)
