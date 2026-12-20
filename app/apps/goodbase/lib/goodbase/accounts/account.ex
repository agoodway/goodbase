defmodule GoodBase.Accounts.Account do
  @moduledoc """
  A tenant. Users reach an account through an `AccountUser` membership.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{AccountUser, Metadata}
  alias GoodBase.Authorization.AccountPermission
  alias GoodBase.TimeZone

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "accounts" do
    field :name, :string
    field :slug, :string
    field :status, Ecto.Enum, values: [:active, :suspended], default: :active
    field :metadata, :map, default: %{}, redact: true
    field :time_zone, :string, default: "Etc/UTC"
    field :permission_mode, Ecto.Enum, values: [:all, :custom], default: :all

    has_many :account_users, AccountUser
    has_many :account_permissions, AccountPermission
    has_many :users, through: [:account_users, :user]

    timestamps(type: :utc_datetime)
  end

  @doc """
  Builds an account changeset. The slug is derived from the name when not given.

  The slug is the account's address in URLs (`/dashboard/accounts/:account_slug`),
  so it is lowercase letters and digits in groups joined by single hyphens.
  """
  def changeset(account, attrs) do
    account
    |> cast(attrs, [:name, :slug, :status, :time_zone])
    |> validate_required([:name, :time_zone])
    |> TimeZone.validate_time_zone(:time_zone)
    |> maybe_generate_slug()
    |> validate_required([:slug])
    |> validate_format(:slug, ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/,
      message: "must be lowercase letters and digits, joined by single hyphens"
    )
    |> validate_length(:slug, max: 100)
    |> unique_constraint(:slug)
  end

  @doc """
  Builds a changeset for updating an account's settings (`time_zone`).
  """
  @spec settings_changeset(t(), map()) :: Ecto.Changeset.t()
  def settings_changeset(account, attrs) do
    account
    |> cast(attrs, [:time_zone], empty_values: [])
    |> validate_required([:time_zone])
    |> TimeZone.validate_time_zone(:time_zone)
  end

  @doc "Whether `slug` has the shape of a generated account slug."
  @spec valid_slug?(term()) :: boolean()
  def valid_slug?(slug) when is_binary(slug), do: slug =~ ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  def valid_slug?(_slug), do: false

  defp maybe_generate_slug(changeset) do
    name = get_field(changeset, :name)

    if is_nil(get_field(changeset, :slug)) and is_binary(name) do
      put_change(changeset, :slug, slugify(name))
    else
      changeset
    end
  end

  defp slugify(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
  end

  @doc "Replaces metadata after applying the optional product validator."
  @spec metadata_changeset(t(), map()) :: Ecto.Changeset.t()
  def metadata_changeset(record, metadata),
    do: Metadata.changeset(record, metadata, :account_metadata_validator)
end
