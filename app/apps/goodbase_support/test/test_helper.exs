ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Re-enable support registries (turned off in config/test.exs for other suites).
# Keyword-merged `:extra_*` keys stay independent of user-app `features:` / `sources:`.
GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_permission_features,
  support: GoodBase.Support.Permissions
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_notification_sources,
  support: GoodBase.Support.Notifications
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_email_template_sources,
  support: GoodBase.Support.EmailTemplates
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_feature_flag_sources,
  support: GoodBase.Support.FeatureFlagSource
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_storage_uploaders,
  support_screenshots: GoodBase.Support.Storage.Screenshots,
  support_attachments: GoodBase.Support.Storage.Attachments
)
