ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_permission_features,
  payments: GoodBase.Payments.Permissions
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_notification_sources,
  payments: GoodBase.Payments.Notifications
)

GoodBase.TestEnv.merge_keyword_env(:goodbase, :extra_email_template_sources,
  payments: GoodBase.Payments.EmailTemplates
)

GoodBase.TestEnv.merge_keyword_env(:goodbase_webhooks, :extra_inbound_handlers,
  stripe: GoodBase.Payments.Stripe.WebhookHandler
)
