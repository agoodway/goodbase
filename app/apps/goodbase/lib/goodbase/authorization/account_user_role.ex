defmodule GoodBase.Authorization.AccountUserRole do
  @moduledoc """
  Assignment of a role to a membership. `account_id` is repeated so composite
  foreign keys make the database reject a membership and role from different
  accounts.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.{Account, AccountUser}
  alias GoodBase.Authorization.Role

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "account_user_roles" do
    belongs_to :account, Account
    belongs_to :account_user, AccountUser
    belongs_to :role, Role

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
