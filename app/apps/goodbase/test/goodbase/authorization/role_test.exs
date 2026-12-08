defmodule GoodBase.Authorization.RoleTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Authorization.{AccountUserRole, Role}

  defp new_role(account), do: %Role{account_id: account.id, role_permissions: []}

  defp insert_role!(account, attrs) do
    account |> new_role() |> Role.changeset(attrs) |> Repo.insert!()
  end

  test "stores a trimmed name and its permissions" do
    account = account_fixture()

    changeset =
      Role.changeset(new_role(account), %{name: " Custom ", permissions: ["fixture:view"]})

    assert {:ok, role} = Repo.insert(changeset)
    assert role.name == "Custom"
    assert Role.permission_names(role) == ["fixture:view"]
  end

  test "accepts string-keyed permissions" do
    account = account_fixture()

    assert {:ok, role} =
             account
             |> new_role()
             |> Role.changeset(%{"name" => "Str", "permissions" => ["roles:view"]})
             |> Repo.insert()

    assert Role.permission_names(role) == ["roles:view"]
  end

  test "replaces the grant set on update" do
    account = account_fixture()
    role = insert_role!(account, %{name: "Editors", permissions: ["members:view", "roles:view"]})
    role = Repo.preload(role, :role_permissions, force: true)

    {:ok, updated} =
      role |> Role.changeset(%{permissions: ["roles:view", "roles:manage"]}) |> Repo.update()

    assert Enum.sort(Role.permission_names(updated)) == ["roles:manage", "roles:view"]

    reloaded = Role |> Repo.get!(role.id) |> Repo.preload(:role_permissions)
    assert Enum.sort(Role.permission_names(reloaded)) == ["roles:manage", "roles:view"]
  end

  test "rejects a permission outside the catalog" do
    changeset =
      Role.changeset(new_role(account_fixture()), %{name: "X", permissions: ["nope:nope"]})

    refute changeset.valid?

    [permission_changeset] =
      Ecto.Changeset.get_change(changeset, :role_permissions) |> List.wrap()

    assert "is not a known permission" in errors_on(permission_changeset).permission
  end

  test "updating an existing role with a blank or nil name is a validation error" do
    role = %Role{name: "Old", role_permissions: []}

    assert "can't be blank" in errors_on(Role.changeset(role, %{name: ""})).name
    assert "can't be blank" in errors_on(Role.changeset(role, %{name: nil})).name
  end

  test "rejects a permissions value that is not a list" do
    changeset = Role.changeset(new_role(account_fixture()), %{name: "X", permissions: "all"})
    assert "is invalid" in errors_on(changeset).role_permissions
  end

  test "requires a name of at most 60 characters without control characters" do
    role = new_role(account_fixture())

    assert "can't be blank" in errors_on(Role.changeset(role, %{name: "  "})).name

    assert "should be at most 60 character(s)" in errors_on(
             Role.changeset(role, %{name: String.duplicate("a", 61)})
           ).name

    assert Role.changeset(role, %{name: String.duplicate("a", 60)}).valid?

    assert "can't contain control characters" in errors_on(Role.changeset(role, %{name: "a\nb"})).name
  end

  test "limits the description to 500 characters" do
    role = new_role(account_fixture())

    assert "should be at most 500 character(s)" in errors_on(
             Role.changeset(role, %{name: "X", description: String.duplicate("a", 501)})
           ).description

    assert Role.changeset(role, %{name: "X", description: String.duplicate("a", 500)}).valid?
  end

  test "never casts template_key or account_id" do
    account = account_fixture()
    other = account_fixture()

    changeset =
      Role.changeset(new_role(account), %{name: "X", template_key: "owner", account_id: other.id})

    assert Ecto.Changeset.get_field(changeset, :template_key) == nil
    assert Ecto.Changeset.get_field(changeset, :account_id) == account.id
  end

  test "owner?/1 is true only for the owner template" do
    assert Role.owner?(%Role{template_key: "owner"})
    refute Role.owner?(%Role{template_key: "admin"})
    refute Role.owner?(%Role{template_key: nil})
  end

  test "names are unique per account, ignoring case" do
    account = account_fixture()
    insert_role!(account, %{name: "Custom"})

    assert {:error, changeset} =
             account |> new_role() |> Role.changeset(%{name: "custom"}) |> Repo.insert()

    assert "has already been taken" in errors_on(changeset).name

    assert {:ok, _} =
             account_fixture()
             |> new_role()
             |> Role.changeset(%{name: "custom"})
             |> Repo.insert()
  end

  test "the database rejects assigning a role to a membership of another account" do
    account = account_fixture()
    other = account_fixture()
    account_user = account_user_fixture(user_fixture(), account)
    role = insert_role!(other, %{name: "Elsewhere"})

    assert_raise Ecto.ConstraintError, fn ->
      Repo.insert(%AccountUserRole{
        account_id: account.id,
        account_user_id: account_user.id,
        role_id: role.id
      })
    end
  end

  test "assigns a role to a membership of the same account" do
    account = account_fixture()
    account_user = account_user_fixture(user_fixture(), account)
    role = insert_role!(account, %{name: "Mine"})

    assert {:ok, _} =
             Repo.insert(%AccountUserRole{
               account_id: account.id,
               account_user_id: account_user.id,
               role_id: role.id
             })

    loaded = Repo.preload(account_user, :roles)
    # The fixture already assigned the Member template role.
    assert Enum.sort(Enum.map(loaded.roles, & &1.name)) == ["Member", "Mine"]
  end
end
