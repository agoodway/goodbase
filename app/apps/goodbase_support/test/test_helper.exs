ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Add the support permission feature (as a product turning support on does).
# The umbrella runs every app's tests in one VM, so append idempotently.
auth_config = Application.get_env(:goodbase, GoodBase.Authorization, [])
features = Keyword.get(auth_config, :features, [])

unless GoodBase.Support.Permissions in features do
  Application.put_env(
    :goodbase,
    GoodBase.Authorization,
    Keyword.put(auth_config, :features, features ++ [GoodBase.Support.Permissions])
  )
end

notif_config = Application.get_env(:goodbase, GoodBase.Notifications, [])
notif_sources = Keyword.get(notif_config, :sources, [])

unless GoodBase.Support.Notifications in notif_sources do
  Application.put_env(
    :goodbase,
    GoodBase.Notifications,
    Keyword.put(notif_config, :sources, notif_sources ++ [GoodBase.Support.Notifications])
  )
end

email_config = Application.get_env(:goodbase, GoodBase.EmailTemplates, [])
email_sources = Keyword.get(email_config, :sources, [])

unless GoodBase.Support.EmailTemplates in email_sources do
  Application.put_env(
    :goodbase,
    GoodBase.EmailTemplates,
    Keyword.put(email_config, :sources, email_sources ++ [GoodBase.Support.EmailTemplates])
  )
end
