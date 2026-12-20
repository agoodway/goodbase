defmodule GoodBase.ServiceAccounts.Credential do
  @moduledoc """
  A secret that authenticates a service account from outside the installation.

  The secret is shown once, when the credential is created. Only its SHA-256
  hash is stored, with the first characters kept so a person can tell
  credentials apart.

  ## Prefixes

  API keys start with `sk_sa_` and OAuth client secrets with `gbsa_sec_`, or
  the prefixes in

      config :goodbase, GoodBase.ServiceAccounts.Credential,
        api_key_prefix: "acme_sa_",
        oauth_secret_prefix: "acme_sec_"
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Credentials.Token
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBase.StorableText

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "service_account_credentials" do
    field :account_id, :binary_id
    field :service_account_id, :binary_id
    field :kind, Ecto.Enum, values: [:api_key, :oauth_client]
    field :oauth_client_id, :binary_id
    field :name, :string
    field :scopes, {:array, :string}
    field :secret_prefix, :string
    field :secret_hash, :string, redact: true
    field :status, Ecto.Enum, values: [:active, :revoked], default: :active
    field :expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :created_by_user_id, :binary_id
    field :revoked_by_user_id, :binary_id
    field :revoked_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every scope a service account credential may hold."
  @spec scopes() :: [String.t()]
  def scopes, do: ScopeCatalog.names(:service_credential)

  @doc "The configured prefix of service account API keys. Checked at startup."
  @spec api_key_prefix() :: String.t()
  def api_key_prefix, do: prefix(:api_key_prefix, "sk_sa_")

  @doc "The configured prefix of service account OAuth client secrets. Checked at startup."
  @spec oauth_secret_prefix() :: String.t()
  def oauth_secret_prefix, do: prefix(:oauth_secret_prefix, "gbsa_sec_")

  defp prefix(key, default),
    do: :goodbase |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @doc """
  Builds the changeset for a new API key. Only the name, scopes and expiry
  come from the caller; an expiry is required.
  """
  @spec api_key_changeset(t(), map()) :: Ecto.Changeset.t()
  def api_key_changeset(credential, attrs),
    do: credential |> oauth_client_changeset(attrs) |> validate_required([:expires_at])

  @doc "Like `api_key_changeset/2`, for an OAuth client. Its expiry is optional."
  @spec oauth_client_changeset(t(), map()) :: Ecto.Changeset.t()
  def oauth_client_changeset(credential, attrs) do
    credential
    |> cast(attrs, [:name, :scopes, :expires_at])
    |> update_change(:scopes, &Enum.uniq/1)
    |> validate_required([:name, :scopes])
    |> StorableText.validate(:name, 100)
    |> validate_subset(:scopes, scopes())
    |> validate_length(:scopes, min: 1, message: "pick at least one")
    |> Token.validate_future(:expires_at)
    |> unique_constraint(:secret_hash)
  end

  @doc "Whether the credential is neither revoked nor expired."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{status: :active, expires_at: nil}), do: true

  def active?(%__MODULE__{status: :active, expires_at: at}),
    do: DateTime.after?(at, DateTime.utc_now())

  def active?(%__MODULE__{}), do: false
end
