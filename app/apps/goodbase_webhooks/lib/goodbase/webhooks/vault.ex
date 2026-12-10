defmodule GoodBase.Webhooks.Vault do
  @moduledoc """
  The Cloak vault that encrypts endpoint signing secrets.

  Ciphers come from `config :goodbase_webhooks, GoodBase.Webhooks.Vault,
  ciphers: [...]`: fixed keys in dev and test, `WEBHOOKS_CLOAK_KEY` in
  production (`config/runtime.exs`). With no cipher every encryption raises,
  so a secret is never stored in plain text.

  To rotate the key, add the new cipher as `default`, keep the old one under
  its own tag, deploy, then run `GoodBase.Webhooks.Release.reencrypt/0`.
  """
  use Cloak.Vault, otp_app: :goodbase_webhooks
end
