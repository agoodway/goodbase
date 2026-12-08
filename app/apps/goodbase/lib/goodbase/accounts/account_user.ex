defmodule GoodBase.Accounts.AccountUser do
  @moduledoc """
  A user's membership in an account, whose roles are held through `account_user_roles`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Authorization.{AccountUserRole, Role}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "account_users" do
    belongs_to :user, User
    belongs_to :account, Account
    has_many :account_user_roles, AccountUserRole
    many_to_many :roles, Role, join_through: AccountUserRole
    has_many :api_keys, GoodBase.Accounts.ApiKey

    timestamps(type: :utc_datetime)
  end

  @doc """
  Builds a membership changeset.
  """
  def changeset(account_user, attrs) do
    account_user
    |> cast(attrs, [:user_id, :account_id])
    |> validate_required([:user_id, :account_id])
    |> unique_constraint([:user_id, :account_id])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:account_id)
  end
end
