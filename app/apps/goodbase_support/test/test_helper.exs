ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Re-enable support registries (turned off in config/test.exs for other suites).
# Keyword-merged `:extra_*` keys stay independent of user-app `features:` / `sources:`.
put_extra = fn key, entry_key, module ->
  current = Application.get_env(:goodbase, key, [])
  Application.put_env(:goodbase, key, Keyword.put(current, entry_key, module))
end

put_extra.(:extra_permission_features, :support, GoodBase.Support.Permissions)
put_extra.(:extra_notification_sources, :support, GoodBase.Support.Notifications)
put_extra.(:extra_email_template_sources, :support, GoodBase.Support.EmailTemplates)
