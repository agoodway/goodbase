defmodule GoodBase.Webhooks.Vault do
  @moduledoc """
  The Cloak vault that encrypts endpoint signing secrets.

  Ciphers configured with `config :goodbase_webhooks, GoodBase.Webhooks.Vault,
  ciphers: [...]` win; dev and test set fixed keys there. Without them the
  vault reads `WEBHOOKS_CLOAK_KEY`, a base64-encoded 32-byte key, when it
  starts, and `WEBHOOKS_CLOAK_KEY_PREVIOUS` while a key rotation is under way.
  Each key's tag comes from a hash of the key, so the two never share one.

  When webhooks is on (`GoodBase.Webhooks.Permissions` in the permission
  catalog) and there is no key, the vault refuses to start, so a release never
  runs without one. When webhooks is off it starts without ciphers; every
  encryption then raises, so a secret is never stored in plain text.

  To rotate the key, move the current key to `WEBHOOKS_CLOAK_KEY_PREVIOUS`,
  set a new `WEBHOOKS_CLOAK_KEY`, deploy, run
  `GoodBase.Webhooks.Release.reencrypt/0`, then unset the previous key.
  """
  use Cloak.Vault, otp_app: :goodbase_webhooks

  alias GoodBase.Authorization.Catalog
  alias GoodBase.EnvCiphers
  alias GoodBase.Webhooks.Inbound.Catalog, as: InboundCatalog

  @env "WEBHOOKS_CLOAK_KEY"
  @previous_env "WEBHOOKS_CLOAK_KEY_PREVIOUS"

  @impl GenServer
  def init(config) do
    if config[:ciphers], do: {:ok, config}, else: init_from_env(config)
  end

  defp init_from_env(config) do
    case EnvCiphers.fetch(@env, @previous_env) do
      {:ok, ciphers} ->
        {:ok, Keyword.put(config, :ciphers, ciphers)}

      :error ->
        if webhooks_enabled?() do
          raise "#{@env} is not set. Webhooks is on, so its signing secrets need a key: " <>
                  "set #{@env} to a base64-encoded 32-byte value (`openssl rand -base64 32`)."
        end

        {:ok, config}
    end
  end

  defp webhooks_enabled? do
    features = Catalog.features()

    GoodBase.Webhooks.Permissions in features or
      GoodBase.Webhooks.Inbound.Permissions in features or
      InboundCatalog.handlers() != []
  end
end
