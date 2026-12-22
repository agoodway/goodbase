defmodule GoodBase.Vault.Key do
  @moduledoc """
  One key in a namespace's keyring.

  `cipher` is a module implementing `GoodBase.Vault.Cipher` with its options,
  such as `{GoodBase.Vault.Ciphers.AESGCM, key: key, tag: "GBV1.1a2b3c4d", namespace: "agent.approvals"}`.
  `tag` is the prefix every ciphertext of this key carries. `source` names the
  key source that supplied it, for status and error messages.

  `inspect/1` never shows the cipher options, which hold key material.
  """

  @enforce_keys [:id, :tag, :cipher, :state, :source]
  defstruct @enforce_keys

  @type state :: :active | :decrypt_only
  @type source :: :config | :dedicated_env | :derived | module()

  @type t :: %__MODULE__{
          id: GoodBase.Vault.key_id(),
          tag: binary(),
          cipher: {module(), keyword()},
          state: state(),
          source: source()
        }

  @doc """
  Calls the key's cipher with `:tag` and `:namespace` added to its options.
  Returns `:error` for any failure, including a cipher that raises.
  """
  @spec run(t(), GoodBase.Vault.namespace(), :encrypt | :decrypt, binary()) ::
          {:ok, binary()} | :error
  def run(%__MODULE__{cipher: {module, opts}, tag: tag}, namespace, fun, data)
      when fun in [:encrypt, :decrypt] do
    case apply(module, fun, [data, Keyword.merge(opts, tag: tag, namespace: namespace)]) do
      {:ok, result} when is_binary(result) -> {:ok, result}
      _other -> :error
    end
  rescue
    _error -> :error
  end

  defimpl Inspect do
    def inspect(key, _opts) do
      {module, _opts} = key.cipher

      "#GoodBase.Vault.Key<#{key.id} #{key.state} #{inspect(key.source)} #{inspect(module)}>"
    end
  end
end
