defmodule GoodBase.Accounts.ApiKey do
  @moduledoc """
  A key for calling the API as one member of one account.

  A key belongs to a membership (`AccountUser`), so it acts as that user in
  that account and stops working when the membership is removed. A `:public`
  key (`pk_...`) reads; a `:private` key (`sk_...`) reads and writes.

  The token is shown once, when the key is created. Only its SHA-256 hash is
  stored, with the first characters kept so a person can tell keys apart.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.AccountUser

  @type t :: %__MODULE__{}

  @prefix_length 12
  @token_format ~r/\A[ps]k_[A-Za-z0-9_-]{43}\z/

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "api_keys" do
    field :name, :string
    field :type, Ecto.Enum, values: [:public, :private], default: :public
    field :token_prefix, :string
    field :token_hash, :string, redact: true
    field :status, Ecto.Enum, values: [:active, :revoked], default: :active
    field :last_used_at, :utc_datetime
    field :expires_at, :utc_datetime

    belongs_to :account_user, AccountUser

    timestamps(type: :utc_datetime)
  end

  @doc """
  Builds the changeset for a new key. Only the name, type and expiry come
  from the caller; the membership and the token are set by the context.
  """
  def changeset(api_key, attrs) do
    api_key
    |> cast(attrs, [:name, :type, :expires_at])
    |> validate_required([:name, :type])
    |> validate_length(:name, max: 100)
    |> foreign_key_constraint(:account_user_id)
    |> unique_constraint(:token_hash)
  end

  @doc """
  Returns whether the key may be used for writes.
  """
  @spec can_write?(t() | nil) :: boolean()
  def can_write?(%__MODULE__{type: :private}), do: true
  def can_write?(_api_key), do: false

  @doc """
  Generates a token: `sk_` for a private key, `pk_` for a public one,
  followed by 32 random bytes in URL-safe Base64.
  """
  @spec generate_token(:public | :private) :: String.t()
  def generate_token(:private), do: "sk_" <> random()
  def generate_token(:public), do: "pk_" <> random()

  defp random, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc """
  Returns whether the value has the shape of a token this app issues.
  """
  @spec token_format?(term()) :: boolean()
  def token_format?(token) when is_binary(token), do: Regex.match?(@token_format, token)
  def token_format?(_token), do: false

  @doc """
  The part of a token kept in the clear, to tell keys apart.
  """
  @spec token_prefix(String.t()) :: String.t()
  def token_prefix(token), do: String.slice(token, 0, @prefix_length)

  @doc """
  Hashes a token for storage and lookup.
  """
  @spec hash_token(String.t()) :: String.t()
  def hash_token(token), do: :sha256 |> :crypto.hash(token) |> Base.encode64()
end
