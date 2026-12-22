defmodule GoodBase.Vault do
  @moduledoc """
  Encrypts values at rest for core, optional apps, plugins and user apps.

  Every value belongs to a namespace, such as `"webhooks.signing_secrets"`,
  and each namespace has its own keyring: one active key that encrypts and
  any number of decrypt-only keys kept during a rotation. A ciphertext names
  the key that wrote it, so a namespace reads values written by any key in
  its keyring. Nothing ever falls back to plain text.

  ## Declaring namespaces

  A namespace comes from one of three places, and the vault records which:

    * an optional umbrella app, through the keyword-merged
      `config :goodbase, :extra_vault_sources, webhooks: GoodBase.Webhooks.VaultNamespaces`
      (set an entry to `false` to drop it);
    * a user app, through `config :goodbase, GoodBase.Vault, sources: [MyApp.VaultNamespaces]`;
    * a plugin, through a `:vault_namespace` registration whose `module`
      implements `GoodBase.Vault.Source`.

  Each source returns declarations as described in `GoodBase.Vault.Namespace`.

  ## Keys

  A namespace resolves its keyring from these sources, in order. The first
  that yields a key supplies the active key; keys from every later source
  that is present are decrypt-only.

    1. `config :goodbase, GoodBase.Vault, namespaces: %{"ns" => [ciphers: [...]]}`,
       for dev and test only. Optional apps set theirs under the
       keyword-merged `config :goodbase, :extra_vault_ciphers, app: %{"ns" => [...]}`,
       so a user app's `namespaces:` map never drops them; the user's entry
       wins for the same namespace.
    2. The namespace's dedicated env var, `GOODBASE_VAULT_KEY_<NS>`, and its
       `_PREVIOUS` (see `GoodBase.Vault.Namespace.dedicated_env/1`).
    3. A key derived from `GOODBASE_VAULT_KEY` (and
       `GOODBASE_VAULT_KEY_PREVIOUS`) with HKDF-SHA256, salt
       `"goodbase.vault.v1"` and info `"<namespace>|enc"`. A namespace with
       `key: :dedicated` skips this source.
    4. The namespace's custom `GoodBase.Vault.KeySource`.

  Keys use the `GBV1.<kid>` tag, where `kid` is the first 8 hex characters
  of the key's SHA-256, and bind `"goodbase.vault.v1|<namespace>|<tag>"` as
  additional authenticated data. Every stored value starts with its key's
  tag in the `GoodBase.Vault.Tag` frame. These formats are stored with every
  value and must never change.

  ## Boot

  `GoodBase.Vault.Server` resolves every keyring when core starts and
  raises `GoodBase.Vault.BootError`, listing every problem, when a required
  namespace has no key, a key is malformed, or a valid key does not match
  the key that wrote the namespace's data. Errors and logs name namespaces
  and env vars, never key material or plain text.

  ## Telemetry

  `[:goodbase, :vault, :encrypt]`, `[:goodbase, :vault, :decrypt]` and
  `[:goodbase, :vault, :boot]`. Decrypt metadata carries `namespace`,
  `key_id` and `active?`, so reads through an old key are visible.
  """

  alias GoodBase.Vault.{DecryptError, HKDF, Key, NoKeyError, Server, Tag}

  @typedoc "A namespace ID, such as `\"webhooks.signing_secrets\"`."
  @type namespace :: String.t()

  @typedoc "A key ID: the first 8 hex characters of the key's SHA-256, or a custom cipher's ID."
  @type key_id :: String.t()

  @type error :: NoKeyError.t() | DecryptError.t()

  @type status :: %{
          namespace: namespace(),
          active: key_id() | nil,
          keys: [key_id()],
          required: boolean()
        }

  @doc "Encrypts `plaintext` with the namespace's active key."
  @spec encrypt(namespace(), binary()) :: {:ok, binary()} | {:error, error()}
  def encrypt(namespace, plaintext) when is_binary(namespace) and is_binary(plaintext) do
    with {:ok, ring} <- ring(namespace),
         {:ok, key} <- encrypting_key(ring, namespace) do
      case Key.run(key, namespace, :encrypt, plaintext) do
        {:ok, body} ->
          emit(:encrypt, namespace, key)
          {:ok, Tag.wrap(key.tag, body)}

        :error ->
          raise "vault namespace #{inspect(namespace)}: key #{key.id} could not encrypt"
      end
    end
  end

  @doc "Like `encrypt/2`, but raises the error."
  @spec encrypt!(namespace(), binary()) :: binary()
  def encrypt!(namespace, plaintext) when is_binary(namespace) and is_binary(plaintext),
    do: namespace |> encrypt(plaintext) |> unwrap!()

  @doc "Decrypts `ciphertext` with the keyring key whose tag it carries."
  @spec decrypt(namespace(), binary()) :: {:ok, binary()} | {:error, error()}
  def decrypt(namespace, ciphertext) when is_binary(namespace) and is_binary(ciphertext) do
    with {:ok, ring} <- ring(namespace),
         {:ok, key, body} <- decrypting_key(ring, namespace, ciphertext) do
      case Key.run(key, namespace, :decrypt, body) do
        {:ok, plaintext} ->
          emit(:decrypt, namespace, key)
          {:ok, plaintext}

        :error ->
          {:error, %DecryptError{namespace: namespace, reason: :invalid}}
      end
    end
  end

  @doc "Like `decrypt/2`, but raises the error."
  @spec decrypt!(namespace(), binary()) :: binary()
  def decrypt!(namespace, ciphertext) when is_binary(namespace) and is_binary(ciphertext),
    do: namespace |> decrypt(ciphertext) |> unwrap!()

  @doc """
  A deterministic HMAC-SHA256 of `data` under a key derived for lookups
  (info `"<namespace>|hmac"`), for columns found by their secret value.
  """
  @spec hmac(namespace(), iodata()) :: binary()
  def hmac(namespace, data) when is_binary(namespace) do
    ring = namespace |> ring() |> unwrap!()
    {_module, opts} = ring |> encrypting_key(namespace) |> unwrap!() |> Map.fetch!(:cipher)

    case Keyword.get(opts, :key) do
      raw when is_binary(raw) and byte_size(raw) > 0 ->
        subkey = HKDF.derive(raw, "goodbase.vault.v1", namespace <> "|hmac", 32)
        :crypto.mac(:hmac, :sha256, subkey, data)

      _none ->
        raise NoKeyError, namespace: namespace, reason: :no_key
    end
  end

  @doc "The namespace's active key, every key in its keyring, and whether it is required."
  @spec status(namespace()) :: status()
  def status(namespace) when is_binary(namespace) do
    ring = namespace |> ring() |> unwrap!()

    %{
      namespace: namespace,
      active: ring.active && ring.active.id,
      keys: Enum.map(ring.keys, & &1.id),
      required: Server.required?(namespace) == true
    }
  end

  @doc "Every declared namespace ID, sorted."
  @spec namespaces() :: [namespace()]
  def namespaces, do: :persistent_term.get({__MODULE__, :namespaces}, [])

  @doc "Resolves every keyring again with the same checks as boot, then publishes them."
  @spec reload() :: :ok
  def reload, do: Server.reload()

  defp ring(namespace) do
    case Server.fetch(namespace) do
      {:ok, ring} -> {:ok, ring}
      :error -> {:error, %NoKeyError{namespace: namespace, reason: :undeclared}}
    end
  end

  defp encrypting_key(%{namespace: %{check_only: true}}, namespace),
    do: {:error, %NoKeyError{namespace: namespace, reason: :no_key}}

  defp encrypting_key(%{active: %Key{} = key}, _namespace), do: {:ok, key}

  defp encrypting_key(_ring, namespace),
    do: {:error, %NoKeyError{namespace: namespace, reason: :no_key}}

  defp decrypting_key(%{keys: []}, namespace, _ciphertext),
    do: {:error, %NoKeyError{namespace: namespace, reason: :no_key}}

  defp decrypting_key(ring, namespace, ciphertext) do
    with {:ok, tag, body} <- Tag.unwrap(ciphertext),
         {:ok, key} <- Map.fetch(ring.by_tag, tag) do
      {:ok, key, body}
    else
      _unknown -> {:error, %DecryptError{namespace: namespace, reason: :unknown_tag}}
    end
  end

  defp emit(event, namespace, key) do
    :telemetry.execute([:goodbase, :vault, event], %{count: 1}, %{
      namespace: namespace,
      key_id: key.id,
      active?: key.state == :active
    })
  end

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, error}), do: raise(error)
end
