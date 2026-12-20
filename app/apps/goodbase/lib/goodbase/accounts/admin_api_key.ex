defmodule GoodBase.Accounts.AdminApiKey do
  @moduledoc """
  An installation-wide API key owned by a superadmin.

  It reaches the installation's admin API actions, and, when `cross_account`
  is set, the account actions that opted in to it. It stops working when it
  expires, when it is revoked, and when its owner stops being a superadmin.

  The token is shown once, when the key is created. Only its SHA-256 hash is
  stored, with the first characters kept so a person can tell keys apart.

  ## Token prefix

  Tokens start with `sk_adm_`, or the prefix in

      config :goodbase, GoodBase.Accounts.AdminApiKey, token_prefix: "acme_adm_"
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User
  alias GoodBase.Credentials.Token
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBase.StorableText

  @type t :: %__MODULE__{}

  @default_prefix "sk_adm_"
  @default_expiry_days 30

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "admin_api_keys" do
    field :name, :string
    field :scopes, {:array, :string}, default: ["api:read"]
    field :cross_account, :boolean, default: false
    field :token_prefix, :string
    field :token_hash, :string, redact: true
    field :status, Ecto.Enum, values: [:active, :revoked], default: :active
    field :expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    belongs_to :admin_user, User
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every scope an admin API key may hold."
  @spec scopes() :: [String.t()]
  def scopes, do: ScopeCatalog.names(:admin_api_key)

  @doc "Lifetime in days of a key created without an expiry."
  @spec default_expiry_days() :: pos_integer()
  def default_expiry_days, do: @default_expiry_days

  @doc "The configured prefix of admin tokens. Checked at startup."
  @spec prefix() :: String.t()
  def prefix do
    :goodbase
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:token_prefix, @default_prefix)
  end

  @doc "Whether the value has the shape of an admin token."
  @spec token_format?(term()) :: boolean()
  def token_format?(token), do: Token.format?(token, prefix())

  @doc "Builds the changeset for a new key. The owner and the token are set by the context."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(key, attrs) do
    key
    |> cast(attrs, [:name, :scopes, :expires_at, :cross_account])
    |> update_change(:scopes, &Enum.uniq(&1 || []))
    |> validate_required([:name, :scopes, :expires_at, :cross_account])
    |> StorableText.validate(:name, 100)
    |> validate_subset(:scopes, scopes())
    |> validate_length(:scopes, min: 1, message: "pick at least one")
    |> Token.validate_future(:expires_at)
    |> foreign_key_constraint(:admin_user_id)
    |> unique_constraint(:token_hash)
  end
end
