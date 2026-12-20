# Tests stub these per process, e.g. to turn email off or fail a send.
Mimic.copy(GoodBase.Notifications)
Mimic.copy(GoodBase.Mailer)
Mimic.copy(ExAws)
Mimic.copy(PgFlow)
Mimic.copy(PgFlow.Queries.Pgmq)
Mimic.copy(PgFlow.Signal.Notify)

ExUnit.start()
GoodBase.TestEnv.isolate_host_plugins()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the fixture feature (a stand-in for a user app's) to the configured ones.
config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(config, :features, [])

unless GoodBase.AuthorizationFixtures.FixtureFeature in features do
  Application.put_env(
    :goodbase,
    GoodBase.Authorization,
    Keyword.put(config, :features, features ++ [GoodBase.AuthorizationFixtures.FixtureFeature])
  )
end

# Add the fixture notification source (a stand-in for a user app's).
GoodBase.NotificationsFixtures.install_fixture_source()
GoodBase.NotificationsFixtures.install_test_links()

# Add the fixture view page type (a stand-in for a user app's).
GoodBase.ViewsFixtures.install_fixture_page()
