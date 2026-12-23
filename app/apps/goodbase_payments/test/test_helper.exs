ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

saved_env =
  for {app, key} <- [
        {:goodbase, :extra_permission_features},
        {:goodbase, :extra_notification_sources},
        {:goodbase, :extra_email_template_sources},
        {:goodbase_webhooks, :extra_inbound_handlers}
      ] do
    {app, key, Application.fetch_env(app, key)}
  end

ExUnit.after_suite(fn _ ->
  for {app, key, prev} <- saved_env do
    case prev do
      {:ok, value} -> Application.put_env(app, key, value)
      :error -> Application.delete_env(app, key)
    end
  end
end)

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
