defmodule GoodBase.Authorization.Role do
  @moduledoc """
  A named set of catalog permissions in one account. Roles seeded from a
  template keep its key in `template_key` through renames and edits; an
  account has at most one role per template key. `lock_version` counts
  updates, so an editor can detect that the role changed since it was opened.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.Authorization.{AccountUserRole, RolePermission}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "roles" do
    field :name, :string
    field :description, :string
    field :template_key, :string
    field :lock_version, :integer, default: 1
    field :member_count, :integer, virtual: true

    belongs_to :account, Account
    has_many :role_permissions, RolePermission, on_replace: :delete
    has_many :account_user_roles, AccountUserRole

    timestamps(type: :utc_datetime)
  end

  @doc """
  Casts the name and description and, when `attrs` has a `permissions` key,
  replaces the role's whole permission set.

  `permissions` is a list of permission names; any other value is a
  `:role_permissions` error. The role's `role_permissions` must be loaded.
  Existing grants of a kept permission are reused; grants left out are
  deleted.

  Names cannot contain control characters, and descriptions only line
  breaks and tabs, so they print safely (e.g. in a terminal).
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(role, attrs) do
    role
    |> cast(attrs, [:name, :description])
    |> update_change(:name, &trim/1)
    |> validate_required([:name])
    |> validate_length(:name, max: 60)
    |> validate_length(:description, max: 500)
    |> validate_format(:name, ~r/\A\P{Cc}*\z/u, message: "can't contain control characters")
    |> validate_format(:description, ~r/\A(?:\P{Cc}|[\t\n\r])*\z/u,
      message: "can't contain control characters other than line breaks and tabs"
    )
    |> unique_constraint(:name,
      name: :roles_account_id_lower_name_index,
      message: "has already been taken"
    )
    |> unique_constraint(:template_key,
      name: :roles_account_id_template_key_index,
      message: "already has a role in this account"
    )
    |> put_permissions(fetch_permissions(attrs))
  end

  @doc """
  Returns whether the role is the account's Owner role.
  """
  @spec owner?(t()) :: boolean()
  def owner?(%__MODULE__{template_key: "owner"}), do: true
  def owner?(%__MODULE__{}), do: false

  @doc """
  Returns the names of the permissions the role grants. `role_permissions`
  must be loaded.
  """
  @spec permission_names(t()) :: [String.t()]
  def permission_names(%__MODULE__{role_permissions: grants}),
    do: Enum.map(grants, & &1.permission)

  defp trim(nil), do: nil
  defp trim(name), do: String.trim(name)

  defp fetch_permissions(attrs) do
    case Map.fetch(attrs, "permissions") do
      {:ok, permissions} -> {:ok, permissions}
      :error -> Map.fetch(attrs, :permissions)
    end
  end

  defp put_permissions(changeset, :error), do: changeset

  defp put_permissions(changeset, {:ok, permissions}) when not is_list(permissions),
    do: add_error(changeset, :role_permissions, "is invalid")

  defp put_permissions(changeset, {:ok, permissions}) do
    existing = Map.new(changeset.data.role_permissions, &{&1.permission, &1})

    rows =
      for name <- Enum.uniq(permissions) do
        existing
        |> Map.get(name, %RolePermission{})
        |> RolePermission.changeset(%{permission: name})
      end

    put_assoc(changeset, :role_permissions, rows)
  end
end
