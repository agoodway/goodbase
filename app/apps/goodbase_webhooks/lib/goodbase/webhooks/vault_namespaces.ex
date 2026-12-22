defmodule GoodBase.Webhooks.VaultNamespaces do
  @moduledoc """
  Declares the `"webhooks.signing_secrets"` vault namespace, which encrypts
  outbound and inbound endpoint signing secrets. Registered through
  `config :goodbase, :extra_vault_sources, webhooks: GoodBase.Webhooks.VaultNamespaces`.

  The namespace is required while webhooks is on (see `enabled?/0`), so a
  release with webhooks on never boots without a key. Production derives
  its key from `GOODBASE_VAULT_KEY`. To rotate it, re-encrypt stored secrets
  with `mix goodbase.vault.reencrypt --namespace webhooks.signing_secrets` or
  `GoodBase.Release.vault_reencrypt/1`.
  """
  @behaviour GoodBase.Vault.Source

  alias GoodBase.Authorization.Catalog
  alias GoodBase.Webhooks.Inbound.Catalog, as: InboundCatalog

  @impl true
  def namespaces do
    [
      [
        id: "webhooks.signing_secrets",
        required: {__MODULE__, :enabled?},
        reencrypt: [
          {GoodBase.Webhooks.Endpoint, [:secret, :previous_secret, :auth_value]},
          {GoodBase.Webhooks.Inbound.Endpoint, [:secret, :previous_secret]}
        ]
      ]
    ]
  end

  @doc """
  Whether webhooks is on: outbound or inbound webhook permissions are in the
  permission catalog, or inbound handlers are configured.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    features = Catalog.features()

    GoodBase.Webhooks.Permissions in features or
      GoodBase.Webhooks.Inbound.Permissions in features or
      InboundCatalog.handlers() != []
  end
end
