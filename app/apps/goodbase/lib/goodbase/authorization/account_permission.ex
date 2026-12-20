defmodule GoodBase.Authorization.AccountPermission do
  @moduledoc """
  One catalog permission allowed for an account when its `permission_mode` is
  `:custom`.

  When an account is in `:all` mode it uses the whole catalog and holds no
  rows here. In `:custom` mode, only permissions listed here (and still in
  the catalog) can be held by members or granted by roles.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Authorization.Catalog

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "account_permissions" do
    field :permission, :string

    belongs_to :account, Account

    timestamps(type: :utc_datetime)
  end

  @doc """
  Validates that the permission is in the catalog.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(account_permission, attrs) do
    account_permission
    |> cast(attrs, [:permission])
    |> validate_required([:permission])
    |> validate_known_permission()
    |> unique_constraint(:permission,
      name: :account_permissions_account_id_permission_index,
      message: "is already allowed for this account"
    )
  end

  defp validate_known_permission(changeset) do
    validate_change(changeset, :permission, fn :permission, name ->
      if MapSet.member?(Catalog.names(), name),
        do: [],
        else: [permission: "is not a known permission"]
    end)
  end
end
