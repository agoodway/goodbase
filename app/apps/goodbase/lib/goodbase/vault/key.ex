defmodule GoodBase.Vault.Key do
  @moduledoc """
  One key in a namespace's keyring.

  `cipher` is a module implementing `Cloak.Cipher` with its options, such as
  `{GoodBase.Vault.Ciphers.AESGCM, key: key, tag: "GBV1.1a2b3c4d", namespace: "agent.approvals"}`
  or a legacy `{Cloak.Ciphers.AES.GCM, tag: "AES.GCM.1a2b3c4d", key: key, iv_length: 12}`.
  `tag` is the prefix every ciphertext of this key carries. `source` names the
  key source that supplied it, for status and error messages.

  `inspect/1` never shows the cipher options, which hold key material.
  """

  @enforce_keys [:id, :tag, :cipher, :state, :source]
  defstruct @enforce_keys

  @type state :: :active | :decrypt_only
  @type source :: :config | :dedicated_env | :legacy_env | :legacy_config | :derived | module()

  @type t :: %__MODULE__{
          id: GoodBase.Vault.key_id(),
          tag: binary(),
          cipher: {module(), keyword()},
          state: state(),
          source: source()
        }

  defimpl Inspect do
    def inspect(key, _opts) do
      {module, _opts} = key.cipher

      "#GoodBase.Vault.Key<#{key.id} #{key.state} #{inspect(key.source)} #{inspect(module)}>"
    end
  end
end
