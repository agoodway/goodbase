defmodule GoodBase.Analytics.CredentialVault do
  @moduledoc """
  Encrypts GoodAnalytics connector credentials with `GoodBase.Vault`.

  GoodAnalytics encrypts `connector.<type>.credential.<name>` settings with
  the module named by `config :good_analytics, :cloak_vault`, calling only
  `encrypt/1` and `decrypt/1`. This module is that module, so credentials
  land in the `"analytics.connector_credentials"` namespace. It also declares
  the namespace and re-encrypts stored credentials after a key rotation.

  The namespace is not required: an install without connectors needs no
  key, and saving a credential without one raises `GoodBase.Vault.NoKeyError`
  and stores nothing.

  GoodAnalytics stores each credential base64-encoded in the jsonb
  `ga_settings.value`, which the generic re-encryption cannot reach, so
  `reencrypt/2` walks those rows itself.
  """

  @behaviour GoodBase.Vault.Source
  @behaviour GoodBase.Vault.Reencryptor

  import Ecto.Query

  alias GoodAnalytics.Settings.Setting
  alias GoodBase.Vault
  alias GoodBase.Vault.{Server, Tag}

  @namespace "analytics.connector_credentials"

  @impl GoodBase.Vault.Source
  def namespaces, do: [[id: @namespace, reencrypt: __MODULE__]]

  @doc "Encrypts a credential for GoodAnalytics."
  @spec encrypt(binary()) :: {:ok, binary()} | {:error, Vault.error()}
  def encrypt(plaintext), do: Vault.encrypt(@namespace, plaintext)

  @doc "Decrypts a credential for GoodAnalytics."
  @spec decrypt(binary()) :: {:ok, binary()} | {:error, Vault.error()}
  def decrypt(ciphertext), do: Vault.decrypt(@namespace, ciphertext)

  @impl GoodBase.Vault.Reencryptor
  def reencrypt(namespace, batch_size) do
    case Server.fetch(namespace.id) do
      {:ok, %{active: nil}} -> {:error, :no_key}
      {:ok, ring} -> {:ok, reencrypt_batches(ring, batch_size, nil, 0)}
      :error -> {:error, :undeclared}
    end
  end

  defp reencrypt_batches(ring, batch_size, after_id, count) do
    rows =
      from(s in Setting,
        where: like(s.key, "connector.%.credential.%"),
        order_by: s.id,
        limit: ^batch_size,
        select: {s.id, s.workspace_id, s.key, s.value}
      )
      |> after_id(after_id)
      |> repo().all(prefix: GoodAnalytics.schema_name())

    count = Enum.reduce(rows, count, &(&2 + reencrypt_row(&1, ring)))

    case List.last(rows) do
      {id, _, _, _} when length(rows) == batch_size ->
        reencrypt_batches(ring, batch_size, id, count)

      _done ->
        count
    end
  end

  defp after_id(query, nil), do: query
  defp after_id(query, id), do: where(query, [s], s.id > ^id)

  # Rows written by the active key, by no key in the keyring, or not in the
  # library's format are left alone.
  defp reencrypt_row({id, workspace_id, key, %{"_v" => encoded} = old}, ring)
       when is_binary(encoded) do
    with {:ok, ciphertext} <- Base.decode64(encoded),
         {:ok, tag, _body} <- Tag.unwrap(ciphertext),
         true <- tag != ring.active.tag and Map.has_key?(ring.by_tag, tag) do
      plaintext = Vault.decrypt!(@namespace, ciphertext)
      new = %{"_v" => Base.encode64(Vault.encrypt!(@namespace, plaintext))}

      {updated, _} =
        from(s in Setting, where: s.id == ^id and s.value == ^old)
        |> repo().update_all([set: [value: new]], prefix: GoodAnalytics.schema_name())

      # GoodAnalytics.Settings caches values under this key for a few minutes.
      GoodAnalytics.Cache.delete!({:ga_setting, workspace_id, key})
      updated
    else
      _skip -> 0
    end
  end

  defp reencrypt_row(_row, _ring), do: 0

  defp repo, do: GoodAnalytics.Repo.repo()
end
