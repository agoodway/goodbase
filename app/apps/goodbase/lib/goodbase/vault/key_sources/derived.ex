defmodule GoodBase.Vault.KeySources.Derived do
  @moduledoc """
  A namespace key derived from a root key with HKDF-SHA256, salt
  `"goodbase.vault.v1"` and info `"<namespace>|enc"`.

  Options: `env:` (the root key variable, `GOODBASE_VAULT_KEY` by default,
  holding a base64-encoded 32-byte value) and `state:` (`:active` by
  default). An unset or blank variable is `:unset`.
  """

  @behaviour GoodBase.Vault.KeySource

  alias GoodBase.Vault.{HKDF, Keyring, Namespace}
  alias GoodBase.Vault.KeySources.Env

  @salt "goodbase.vault.v1"

  @impl true
  def fetch(%Namespace{} = ns, opts) do
    name = Keyword.get(opts, :env, "GOODBASE_VAULT_KEY")

    case Env.read(name) do
      :unset ->
        :unset

      {:ok, root} ->
        key = HKDF.derive(root, @salt, ns.id <> "|enc")
        {:ok, [Keyring.aes_key(ns.id, key, Keyword.get(opts, :state, :active), :derived)]}

      :error ->
        {:error, Env.malformed(name)}
    end
  end
end
