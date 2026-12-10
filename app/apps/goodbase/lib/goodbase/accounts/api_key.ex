defmodule GoodBase.Accounts.ApiKey do
  @moduledoc """
  A key for calling the API as one member of one account.

  A key belongs to a membership (`AccountUser`), so it acts as that user in
  that account and stops working when the membership is removed.

  A key holds scopes, as an OAuth token for MCP does: `api:read` and
  `api:write` for the JSON API, `mcp:read` and `mcp:write` for the account's
  MCP endpoint. Each API action and MCP tool declares the scope it needs and
  the permission the member must hold (`GoodBaseWeb.ApiAccess`,
  `GoodBase.MCP.Tools`). Write does not imply read.

  The token is shown once, when the key is created. Only its SHA-256 hash is
  stored, with the first characters kept so a person can tell keys apart.

  ## Token prefix

  New tokens start with `sk_`, or the prefix in

      config :goodbase, GoodBase.Accounts.ApiKey, token_prefix: "acme_sk_"

  The prefix is letters, digits and underscores, ending in `_`. Tokens issued
  with `sk_` or `pk_` (before keys had scopes) keep working after it changes.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.AccountUser

  @type t :: %__MODULE__{}

  @read "api:read"
  @scopes [@read, "api:write", "mcp:read", "mcp:write"]

  @default_prefix "sk_"
  # Prefixes this app issued before the prefix was configurable.
  @legacy_prefixes ["sk_", "pk_"]
  @prefix_format ~r/\A[A-Za-z0-9_]*_\z/
  @random_format ~r/\A[A-Za-z0-9_-]{43}\z/
  # How much of the random part the stored prefix keeps.
  @shown_random 9

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "api_keys" do
    field :name, :string
    field :scopes, {:array, :string}, default: [@read]
    field :token_prefix, :string
    field :token_hash, :string, redact: true
    field :status, Ecto.Enum, values: [:active, :revoked], default: :active
    field :last_used_at, :utc_datetime
    field :expires_at, :utc_datetime

    belongs_to :account_user, AccountUser

    timestamps(type: :utc_datetime)
  end

  @doc "Every scope a key may hold."
  @spec scopes() :: [String.t()]
  def scopes, do: @scopes

  @doc """
  Builds the changeset for a new key. Only the name, scopes and expiry come
  from the caller; the membership and the token are set by the context.

  A key needs at least one scope, and only known ones.
  """
  def changeset(api_key, attrs) do
    api_key
    |> cast(attrs, [:name, :scopes, :expires_at])
    |> update_change(:scopes, &Enum.uniq/1)
    |> validate_required([:name])
    |> validate_length(:name, max: 100)
    |> validate_subset(:scopes, @scopes)
    |> validate_length(:scopes, min: 1, message: "pick at least one")
    |> foreign_key_constraint(:account_user_id)
    |> unique_constraint(:token_hash)
  end

  @doc """
  Generates a token: the configured prefix followed by 32 random bytes in
  URL-safe Base64.
  """
  @spec generate_token() :: String.t()
  def generate_token, do: prefix() <> random()

  defp random, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc """
  The prefix new tokens start with. Raises `ArgumentError` for a configured
  prefix that is not letters, digits and underscores ending in `_`.
  """
  @spec prefix() :: String.t()
  def prefix do
    prefix =
      :goodbase
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:token_prefix, @default_prefix)

    if is_binary(prefix) and Regex.match?(@prefix_format, prefix) do
      prefix
    else
      raise ArgumentError,
            "config :goodbase, GoodBase.Accounts.ApiKey, token_prefix: must be letters, " <>
              "digits and underscores ending in \"_\", got: #{inspect(prefix)}"
    end
  end

  @doc """
  Returns whether the value has the shape of a token this app issues: a
  current or legacy prefix, then the random part.
  """
  @spec token_format?(term()) :: boolean()
  def token_format?(token) when is_binary(token) do
    Enum.any?(Enum.uniq([prefix() | @legacy_prefixes]), fn prefix ->
      String.starts_with?(token, prefix) and
        Regex.match?(
          @random_format,
          binary_part(token, byte_size(prefix), byte_size(token) - byte_size(prefix))
        )
    end)
  end

  def token_format?(_token), do: false

  @doc """
  The part of a token kept in the clear, to tell keys apart: everything but
  the last 34 of its 43 random characters.
  """
  @spec token_prefix(String.t()) :: String.t()
  def token_prefix(token), do: String.slice(token, 0, byte_size(token) - 43 + @shown_random)

  @doc """
  Hashes a token for storage and lookup.
  """
  @spec hash_token(String.t()) :: String.t()
  def hash_token(token), do: :sha256 |> :crypto.hash(token) |> Base.encode64()
end
