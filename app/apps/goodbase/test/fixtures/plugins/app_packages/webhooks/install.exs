import Config

config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]

if System.fetch_env!("PACKAGE_SCENARIO") != "excluded" do
  config :goodbase, :extra_plugin_validators,
    inbound_webhooks: GoodBase.Webhooks.Inbound.PluginExtension

  config :goodbase, :plugin_impact_providers, inbound_webhooks: GoodBase.Webhooks.Inbound
  config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug
  config :goodbase_webhooks, GoodBase.Webhooks, sources: []
  config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: []

  config :goodbase, :extra_plugins,
    webhooks: %{
      id: "goodbase.webhooks",
      app: :goodbase_webhooks,
      entry: GoodBase.Webhooks.Plugin,
      adapter: GoodBase.Plugins.NoServices,
      activation: :installation,
      grants: [],
      allowed_kinds: [:workload_source, :pgflow_group, :runtime]
    }

  config :goodbase, PgFlow, repo: GoodBase.Repo, max_concurrency: 10

  config :goodbase, GoodBase.Plugins.Runtime,
    provider_deadline_ms: 30_000,
    host_shutdown_ms: 5_000

  config :goodbase, :extra_vault_sources, webhooks: GoodBase.Webhooks.VaultNamespaces

  config :goodbase, :extra_vault_ciphers,
    webhooks: %{
      "webhooks.signing_secrets" => [
        ciphers: [
          default:
            {GoodBase.Vault.Ciphers.AESGCM,
             key: :crypto.hash(:sha256, "disposable-webhooks-fixture")}
        ]
      ]
    }
end
