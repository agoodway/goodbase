defmodule GoodBase.Vault.Namespace do
  @moduledoc """
  A declared vault namespace.

  A `GoodBase.Vault.Source` returns each declaration as a keyword list:

      [
        id: "webhooks.signing_secrets",
        required: {GoodBase.Webhooks.VaultNamespaces, :enabled?},
        legacy_env: {"WEBHOOKS_CLOAK_KEY", "WEBHOOKS_CLOAK_KEY_PREVIOUS"},
        legacy_config: {:goodbase_webhooks, GoodBase.Webhooks.Vault},
        reencrypt: [{GoodBase.Webhooks.Endpoint, [:secret, :previous_secret]}]
      ]

  Only `:id` is required. The vault sets `:owner` from where the declaration
  came from; a source never chooses it.

    * `:id` - a lowercase dotted ID with at least two segments, whose first
      segment (or, for a plugin, the plugin ID) names the owner. See `valid_id?/1`.
    * `:required` - `:always`, `:never` (default), or `{module, function}`
      naming a zero-arity function the vault calls once at boot, after the
      domain catalogs are validated. A required namespace without an active
      key stops boot.
    * `:key` - `:derived` (default) accepts a key derived from
      `GOODBASE_VAULT_KEY`; `:dedicated` demands the namespace's own
      `GOODBASE_VAULT_KEY_<NS>` (or config or a custom key source).
    * `:legacy_env` - `{env, previous_env}` read through
      `GoodBase.EnvCiphers`, so values written by an app's own vault keep
      their tags.
    * `:legacy_config` - `{otp_app, module}` whose `ciphers:` config an app's
      own vault used; read in dev and test, after namespace config.
    * `:key_source` - `{module, opts}` implementing `GoodBase.Vault.KeySource`.
    * `:reencrypt` - `[{schema, [field]}]` for the generic re-encryption
      engine, or a module implementing `GoodBase.Vault.Reencryptor`.
    * `:check_only` - `true` for a key the vault validates at boot but never
      encrypts with, such as a key a library reads from its own config.
  """

  @enforce_keys [:id, :owner]
  defstruct [
    :id,
    :owner,
    :legacy_env,
    :legacy_config,
    :key_source,
    required: :never,
    key: :derived,
    reencrypt: [],
    check_only: false
  ]

  @type owner :: {:core | :app | :plugin | :user, String.t()}
  @type required :: :always | :never | {module(), atom()}

  @type t :: %__MODULE__{
          id: GoodBase.Vault.namespace(),
          owner: owner(),
          required: required(),
          key: :derived | :dedicated,
          legacy_env: {String.t(), String.t()} | nil,
          legacy_config: {atom(), module()} | nil,
          key_source: {module(), keyword()} | nil,
          reencrypt: [{module(), [atom()]}] | module(),
          check_only: boolean()
        }

  @typedoc "A declaration as a `GoodBase.Vault.Source` returns it."
  @type spec :: [
          id: GoodBase.Vault.namespace(),
          required: required(),
          key: :derived | :dedicated,
          legacy_env: {String.t(), String.t()},
          legacy_config: {atom(), module()},
          key_source: {module(), keyword()},
          reencrypt: [{module(), [atom()]}] | module(),
          check_only: boolean()
        ]

  @id ~r/\A[a-z][a-z0-9_-]*(?:\.[a-z][a-z0-9_-]*)+\z/

  @doc """
  Whether `id` is a namespace ID: plugin-ID characters (`a-z`, `0-9`, `_`,
  `-`), at least two dot-separated segments, at most 128 bytes.
  """
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and byte_size(id) <= 128 and Regex.match?(@id, id)

  @doc """
  The namespace's dedicated key variable: `GOODBASE_VAULT_KEY_` plus the
  uppercased ID with `.` as `__` and `-` as `_`. The rotation variable adds
  `_PREVIOUS`.

      iex> GoodBase.Vault.Namespace.dedicated_env("agent.approvals")
      {"GOODBASE_VAULT_KEY_AGENT__APPROVALS", "GOODBASE_VAULT_KEY_AGENT__APPROVALS_PREVIOUS"}
  """
  @spec dedicated_env(GoodBase.Vault.namespace()) :: {String.t(), String.t()}
  def dedicated_env(id) do
    name =
      "GOODBASE_VAULT_KEY_" <>
        (id |> String.replace(".", "__") |> String.replace("-", "_") |> String.upcase())

    {name, name <> "_PREVIOUS"}
  end
end
