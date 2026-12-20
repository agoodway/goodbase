defmodule GoodBase.Authorization.RolePermission do
  @moduledoc """
  One catalog permission granted by a role. A permission is held or not;
  there are no per-grant options.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Authorization.{Catalog, Role}

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "role_permissions" do
    field :permission, :string

    belongs_to :role, Role

    timestamps(type: :utc_datetime)
  end

  @doc """
  Validates that the permission is in the catalog.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(role_permission, attrs) do
    role_permission
    |> cast(attrs, [:permission])
    |> validate_required([:permission])
    |> validate_known_permission()
    |> unique_constraint(:permission,
      name: :role_permissions_role_id_permission_index,
      message: "is already granted by this role"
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
