defmodule GoodBase.AuthorizationWritesTest do
  use GoodBase.DataCase, async: true

  import ExUnit.CaptureLog
  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{AccountUser, Impersonation, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Authorization.{AccountUserRole, Catalog, Role, RolePermission}

  setup do
    account = account_fixture()

    {owner, owner_au} = member(account, :owner)
    {admin, admin_au} = member(account, :admin)
    {member, member_au} = member(account, :member)

    %{
      account: account,
      owner_au: owner_au,
      admin_au: admin_au,
      member_au: member_au,
      owner_scope: account_scope_fixture(owner, account),
      admin_scope: account_scope_fixture(admin, account),
      member_scope: account_scope_fixture(member, account)
    }
  end

  defp member(account, key) do
    user = user_fixture()
    {user, account_user_fixture(user, account, key)}
  end

  defp template(account, key), do: Authorization.template_role(account.id, key)

  defp role_ids_of(account_user_id) do
    Repo.all(
      from aur in AccountUserRole,
        where: aur.account_user_id == ^account_user_id,
        select: aur.role_id
    )
  end

  describe "permission_transaction/3" do
    test "runs the function with a fresh resolution when the permission is held", ctx do
      assert {:ok, resolved} =
               Authorization.permission_transaction(
                 ctx.admin_scope,
                 "roles:manage",
                 fn resolved ->
                   {:ok, resolved}
                 end
               )

      assert resolved.account_user.id == ctx.admin_au.id
      refute resolved.owner?
    end

    test "is unauthorized for a stale scope and does not run the function", ctx do
      Repo.delete_all(from aur in AccountUserRole, where: aur.account_user_id == ^ctx.admin_au.id)
      parent = self()

      assert {:error, :unauthorized} =
               Authorization.permission_transaction(ctx.admin_scope, "roles:manage", fn _ ->
                 send(parent, :ran)
                 {:ok, :ran}
               end)

      refute_received :ran
    end

    test "is unauthorized for a nil scope and a member lacking the permission", ctx do
      assert {:error, :unauthorized} =
               Authorization.permission_transaction(nil, "roles:manage", fn _ -> {:ok, 1} end)

      assert {:error, :unauthorized} =
               Authorization.permission_transaction(ctx.member_scope, "roles:manage", fn _ ->
                 {:ok, 1}
               end)
    end

    test "raises for a permission outside the catalog", ctx do
      assert_raise ArgumentError, fn ->
        Authorization.permission_transaction(ctx.admin_scope, "nope:nope", fn _ -> {:ok, 1} end)
      end
    end

    test "rolls back when the function returns an error", ctx do
      assert {:error, :boom} =
               Authorization.permission_transaction(ctx.admin_scope, "roles:manage", fn _ ->
                 role_fixture(ctx.account, %{name: "Rolled back"})
                 {:error, :boom}
               end)

      refute Repo.get_by(Role, account_id: ctx.account.id, name: "Rolled back")
    end
  end

  describe "writes while impersonating" do
    setup %{account: account} do
      {owner, _} = member(account, :owner)
      {admin, _} = member(account, :admin)

      token_id =
        Accounts.session_token_id(Accounts.generate_user_session_token(owner))

      {:ok, row} =
        Impersonation.start(account_scope_fixture(owner, account), admin.id,
          session_token_id: token_id
        )

      {:ok, impersonator, target} = Impersonation.check(row, owner)

      {:ok, scope} =
        Scope.for_user(owner)
        |> Scope.impersonate(target.user, impersonator)
        |> Authorization.load_scope(account)

      %{owner: owner, token_id: token_id, impersonated_scope: scope}
    end

    test "are authorized as the target", ctx do
      assert {:ok, _role} =
               Authorization.create_role(ctx.impersonated_scope, %{
                 name: "Viewers",
                 permissions: ["members:view"]
               })

      # The owner could grant fixture:restricted; the admin they act as can't.
      assert {:error, :unauthorized} =
               Authorization.create_role(ctx.impersonated_scope, %{
                 name: "Restricted",
                 permissions: ["fixture:restricted"]
               })
    end

    test "are refused once the impersonation ended", ctx do
      {:ok, [_]} = Impersonation.stop(ctx.owner, ctx.token_id, :stopped)

      assert {:error, :unauthorized} =
               Authorization.create_role(ctx.impersonated_scope, %{name: "Late", permissions: []})

      assert {:error, :unauthorized} =
               Authorization.permission_transaction(
                 ctx.impersonated_scope,
                 "members:view",
                 fn _ ->
                   flunk("ran after the impersonation ended")
                 end
               )

      refute Repo.get_by(Role, account_id: ctx.account.id, name: "Late")
    end
  end

  describe "change_permissions/3" do
    test "broadcasts {:permissions_changed, account_id} after a successful change", ctx do
      account_id = ctx.account.id
      assert :ok = Authorization.subscribe(account_id)
      assert {:ok, _role} = Authorization.create_role(ctx.admin_scope, %{name: "X"})
      assert_receive {:permissions_changed, ^account_id}
    end

    test "does not broadcast when the change fails", ctx do
      assert :ok = Authorization.subscribe(ctx.account.id)
      assert {:error, :unauthorized} = Authorization.create_role(ctx.member_scope, %{name: "X"})
      assert {:error, %Ecto.Changeset{}} = Authorization.create_role(ctx.admin_scope, %{name: ""})
      refute_receive {:permissions_changed, _}
    end

    test "permissions_topic/1 names the account" do
      assert Authorization.permissions_topic("abc") == "account:abc:permissions"
    end
  end

  describe "roles" do
    test "list_roles/1 orders Owner, Admin, Member, then custom roles by name, with member counts",
         ctx do
      role_fixture(ctx.account, %{name: "zebra"})
      held = role_fixture(ctx.account, %{name: "Beta"})
      role_fixture(ctx.account, %{name: "alpha"})
      assign_role(ctx.member_au, held)

      roles = Authorization.list_roles(ctx.admin_scope)

      assert Enum.map(roles, & &1.name) == ["Owner", "Admin", "Member", "alpha", "Beta", "zebra"]

      assert Map.new(roles, &{&1.name, &1.member_count}) == %{
               "Owner" => 1,
               "Admin" => 1,
               "Member" => 1,
               "alpha" => 0,
               "Beta" => 1,
               "zebra" => 0
             }

      admin = Enum.find(roles, &(&1.name == "Admin"))
      assert "roles:manage" in Role.permission_names(admin)
    end

    test "an admin creates a role with permissions they hold", ctx do
      assert {:ok, role} =
               Authorization.create_role(ctx.admin_scope, %{
                 name: "Support",
                 permissions: ["members:view", "fixture:view"]
               })

      assert role.account_id == ctx.account.id
      assert role.template_key == nil
      assert Enum.sort(Role.permission_names(role)) == ["fixture:view", "members:view"]
    end

    test "an admin cannot create a role granting fixture:restricted", ctx do
      assert {:error, :unauthorized} =
               Authorization.create_role(ctx.admin_scope, %{
                 name: "Refunder",
                 permissions: ["fixture:restricted"]
               })

      refute Repo.get_by(Role, account_id: ctx.account.id, name: "Refunder")
    end

    test "an owner can create a role granting fixture:restricted", ctx do
      assert {:ok, role} =
               Authorization.create_role(ctx.owner_scope, %{
                 name: "Refunder",
                 permissions: ["fixture:restricted"]
               })

      assert Role.permission_names(role) == ["fixture:restricted"]
    end

    test "creating with an invalid name returns the changeset", ctx do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Authorization.create_role(ctx.admin_scope, %{name: "Admin"})

      assert %{name: ["has already been taken"]} = errors_on(changeset)
    end

    test "a member cannot create a role", ctx do
      assert {:error, :unauthorized} =
               Authorization.create_role(ctx.member_scope, %{name: "Nope"})
    end

    test "an admin cannot edit a role that grants more than they hold", ctx do
      {:ok, role} =
        Authorization.create_role(ctx.owner_scope, %{
          name: "Refunder",
          permissions: ["fixture:restricted"]
        })

      assert {:error, :unauthorized} =
               Authorization.update_role(ctx.admin_scope, role.id, %{name: "Renamed"})

      assert {:error, :unauthorized} = Authorization.delete_role(ctx.admin_scope, role.id)
    end

    test "an admin cannot widen a role beyond what they hold", ctx do
      role = role_fixture(ctx.account, %{name: "Plain", permissions: ["members:view"]})

      assert {:error, :unauthorized} =
               Authorization.update_role(ctx.admin_scope, role.id, %{
                 permissions: ["members:view", "fixture:restricted"]
               })

      assert {:ok, updated} =
               Authorization.update_role(ctx.admin_scope, role.id, %{
                 permissions: ["fixture:view"]
               })

      assert Role.permission_names(updated) == ["fixture:view"]
    end

    test "update_role increments lock_version and refuses a stale lock_version with :stale",
         ctx do
      role = role_fixture(ctx.account, %{name: "Versioned"})
      assert role.lock_version == 1

      assert {:ok, v2} =
               Authorization.update_role(ctx.admin_scope, role.id, %{name: "V2"}, lock_version: 1)

      assert v2.lock_version == 2
      assert v2.name == "V2"

      assert {:error, :stale} =
               Authorization.update_role(ctx.admin_scope, role.id, %{name: "V3"}, lock_version: 1)

      assert {:ok, v3} = Authorization.update_role(ctx.admin_scope, role.id, %{name: "V3"})
      assert v3.lock_version == 3
      assert Repo.get!(Role, role.id).name == "V3"
    end

    test "update_role with an invalid name returns the changeset", ctx do
      role = role_fixture(ctx.account)

      assert {:error, %Ecto.Changeset{}} =
               Authorization.update_role(ctx.admin_scope, role.id, %{name: ""})
    end

    test "Owner cannot be updated or deleted, even by an owner", ctx do
      owner_role = template(ctx.account, "owner")

      assert {:error, :locked} =
               Authorization.update_role(ctx.owner_scope, owner_role.id, %{name: "Boss"})

      assert {:error, :locked} = Authorization.delete_role(ctx.owner_scope, owner_role.id)
      assert Repo.get!(Role, owner_role.id).name == "Owner"
    end

    test "Admin and Member can be renamed and keep their template_key", ctx do
      for key <- ["admin", "member"] do
        role = template(ctx.account, key)

        assert {:ok, renamed} =
                 Authorization.update_role(ctx.owner_scope, role.id, %{name: "Renamed #{key}"})

        assert renamed.template_key == key
        assert renamed.name == "Renamed #{key}"
      end
    end

    test "a role held by a member cannot be deleted", ctx do
      assert {:error, :in_use} =
               Authorization.delete_role(ctx.owner_scope, template(ctx.account, "member").id)

      assert Authorization.template_role(ctx.account.id, "member")
    end

    test "an unheld role is deleted", ctx do
      role = role_fixture(ctx.account, %{name: "Temp", permissions: ["members:view"]})
      assert {:ok, %Role{}} = Authorization.delete_role(ctx.admin_scope, role.id)
      refute Repo.get(Role, role.id)
      assert Repo.all(from rp in RolePermission, where: rp.role_id == ^role.id) == []
    end

    test "a member cannot delete a role and a missing role is :not_found", ctx do
      role = role_fixture(ctx.account)
      assert {:error, :unauthorized} = Authorization.delete_role(ctx.member_scope, role.id)

      assert {:error, :not_found} =
               Authorization.delete_role(ctx.admin_scope, Ecto.UUID.generate())

      assert {:error, :not_found} = Authorization.update_role(ctx.admin_scope, "nope", %{})
    end

    test "get_role/2 returns the role with permissions and member count", ctx do
      member_role = template(ctx.account, "member")
      assert {:ok, role} = Authorization.get_role(ctx.member_scope, member_role.id)
      assert role.member_count == 1

      assert Enum.sort(Role.permission_names(role)) == Enum.sort(Catalog.template(:member))
    end

    test "get_role/2 is :not_found for another account's role and for a non-UUID id", ctx do
      other = role_fixture(account_fixture())
      assert {:error, :not_found} = Authorization.get_role(ctx.admin_scope, other.id)
      assert {:error, :not_found} = Authorization.get_role(ctx.admin_scope, "not-a-uuid")
    end

    test "change_role/2 returns a changeset", ctx do
      role = Repo.preload(template(ctx.account, "member"), :role_permissions)
      assert %Ecto.Changeset{valid?: false} = Authorization.change_role(role, %{name: ""})
      assert %Ecto.Changeset{valid?: true} = Authorization.change_role(role)
    end
  end

  describe "set_member_roles/3" do
    test "replaces the member's roles and returns them loaded", ctx do
      custom = role_fixture(ctx.account, %{name: "Custom", permissions: ["members:view"]})
      admin_role = template(ctx.account, "admin")

      assert {:ok, %AccountUser{} = updated} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
                 custom.id,
                 admin_role.id
               ])

      assert updated.user.id == ctx.member_au.user_id
      assert Enum.sort(Enum.map(updated.roles, & &1.name)) == ["Admin", "Custom"]
      assert Enum.sort(role_ids_of(ctx.member_au.id)) == Enum.sort([custom.id, admin_role.id])
    end

    test "broadcasts a permissions change", ctx do
      account_id = ctx.account.id
      Authorization.subscribe(account_id)
      custom = role_fixture(ctx.account)

      assert {:ok, _} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [custom.id])

      assert_receive {:permissions_changed, ^account_id}
    end

    test "an admin cannot give or take Owner", ctx do
      owner_role = template(ctx.account, "owner")
      member_role = template(ctx.account, "member")

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
                 member_role.id,
                 owner_role.id
               ])

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.owner_au.id, [])

      assert role_ids_of(ctx.owner_au.id) == [owner_role.id]
      assert role_ids_of(ctx.member_au.id) == [member_role.id]
    end

    test "an admin cannot change any role of a member who holds Owner", ctx do
      owner_role = template(ctx.account, "owner")
      member_role = template(ctx.account, "member")

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.owner_au.id, [
                 owner_role.id,
                 member_role.id
               ])

      assert role_ids_of(ctx.owner_au.id) == [owner_role.id]
    end

    test "an admin cannot assign a role granting fixture:restricted", ctx do
      {:ok, refunder} =
        Authorization.create_role(ctx.owner_scope, %{
          name: "Refunder",
          permissions: ["fixture:restricted"]
        })

      member_role = template(ctx.account, "member")

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
                 member_role.id,
                 refunder.id
               ])

      assert role_ids_of(ctx.member_au.id) == [member_role.id]
    end

    test "an admin cannot take away a role granting fixture:restricted", ctx do
      {:ok, refunder} =
        Authorization.create_role(ctx.owner_scope, %{
          name: "Refunder",
          permissions: ["fixture:restricted"]
        })

      assign_role(ctx.member_au, refunder)
      member_role = template(ctx.account, "member")

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [member_role.id])
    end

    test "an owner can make another owner, then drop their own Owner", ctx do
      owner_role = template(ctx.account, "owner")

      assert {:ok, _} =
               Authorization.set_member_roles(ctx.owner_scope, ctx.admin_au.id, [owner_role.id])

      assert {:ok, updated} = Authorization.set_member_roles(ctx.owner_scope, ctx.owner_au.id, [])
      assert updated.roles == []
      assert role_ids_of(ctx.admin_au.id) == [owner_role.id]
    end

    test "the only owner cannot drop their own Owner", ctx do
      owner_role = template(ctx.account, "owner")
      admin_role = template(ctx.account, "admin")

      assert {:error, :last_owner} =
               Authorization.set_member_roles(ctx.owner_scope, ctx.owner_au.id, [admin_role.id])

      assert role_ids_of(ctx.owner_au.id) == [owner_role.id]
    end

    test "a role id from another account, or a non-UUID id, is :not_found", ctx do
      other = role_fixture(account_fixture())

      assert {:error, :not_found} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [other.id])

      assert {:error, :not_found} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, ["nope"])

      assert {:error, :not_found} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
                 Ecto.UUID.generate()
               ])
    end

    test "an unknown or foreign member is :not_found", ctx do
      {_user, foreign_au} = member(account_fixture(), :member)
      role = role_fixture(ctx.account)

      assert {:error, :not_found} =
               Authorization.set_member_roles(ctx.admin_scope, foreign_au.id, [role.id])

      assert {:error, :not_found} =
               Authorization.set_member_roles(ctx.admin_scope, "nope", [role.id])
    end

    test "a member without members:assign_roles is unauthorized", ctx do
      role = role_fixture(ctx.account)

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.member_scope, ctx.member_au.id, [role.id])
    end

    test "a member may be left with no roles", ctx do
      assert {:ok, updated} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [])

      assert updated.roles == []
      assert role_ids_of(ctx.member_au.id) == []
    end
  end

  describe "guard_member_change/2" do
    test "requires the caller to cover every role the target holds", ctx do
      {:ok, resolved_admin} = Authorization.authorize(ctx.admin_scope, "roles:manage")
      {:ok, resolved_owner} = Authorization.authorize(ctx.owner_scope, "roles:manage")

      assert :ok = Authorization.guard_member_change(resolved_admin, ctx.member_au)

      assert {:error, :unauthorized} =
               Authorization.guard_member_change(resolved_admin, ctx.owner_au)

      assert :ok = Authorization.guard_member_change(resolved_owner, ctx.owner_au)
    end
  end

  describe "a role holding a grant that left the catalog" do
    setup ctx do
      role = role_fixture(ctx.account, %{name: "Legacy", permissions: ["members:view"]})

      Repo.insert!(%RolePermission{role_id: role.id, permission: "legacy:gone"})
      %{legacy: role}
    end

    test "an owner can update it, and a new permission list drops the stale row", ctx do
      assert {:ok, renamed} =
               Authorization.update_role(ctx.owner_scope, ctx.legacy.id, %{name: "Renamed"})

      assert "legacy:gone" in Role.permission_names(renamed)

      assert {:ok, cleaned} =
               Authorization.update_role(ctx.owner_scope, ctx.legacy.id, %{
                 permissions: ["members:view"]
               })

      assert Role.permission_names(cleaned) == ["members:view"]
      refute Repo.get_by(RolePermission, role_id: ctx.legacy.id, permission: "legacy:gone")
    end

    test "an owner can delete it", ctx do
      assert {:ok, %Role{}} = Authorization.delete_role(ctx.owner_scope, ctx.legacy.id)
    end

    test "an admin holding its in-catalog grants can edit and assign it", ctx do
      assert {:ok, _} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [ctx.legacy.id])

      assert {:ok, _} = Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [])

      assert {:ok, _} =
               Authorization.update_role(ctx.admin_scope, ctx.legacy.id, %{name: "Again"})
    end

    test "guard_member_change/2 covers a member holding it", ctx do
      assign_role(ctx.member_au, ctx.legacy)
      {:ok, resolved} = Authorization.authorize(ctx.admin_scope, "roles:manage")
      assert :ok = Authorization.guard_member_change(resolved, ctx.member_au)
    end
  end

  describe "a role holding a stale grant and an in-catalog grant the admin lacks" do
    setup ctx do
      role =
        role_fixture(ctx.account, %{
          name: "Mixed",
          permissions: ["members:view", "fixture:restricted"]
        })

      Repo.insert!(%RolePermission{role_id: role.id, permission: "legacy:gone"})
      %{mixed: role}
    end

    test "an admin cannot update, delete or assign it", ctx do
      assert {:error, :unauthorized} =
               Authorization.update_role(ctx.admin_scope, ctx.mixed.id, %{name: "Again"})

      assert {:error, :unauthorized} = Authorization.delete_role(ctx.admin_scope, ctx.mixed.id)

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [ctx.mixed.id])

      assert Repo.get(Role, ctx.mixed.id)
    end
  end

  describe "change_permissions/3 inside an outer transaction" do
    test "publishes after the outer commit and drops broadcasts on rollback", ctx do
      id = ctx.account.id
      Phoenix.PubSub.subscribe(GoodBase.PubSub, Authorization.permissions_topic(id))

      assert {:error, :cancel} =
               Repo.transaction(fn ->
                 assert {:ok, _} =
                          Authorization.create_role(ctx.admin_scope, %{name: "Discarded"})

                 Repo.rollback(:cancel)
               end)

      refute_received {:permissions_changed, ^id}

      Repo.transaction(fn ->
        assert {:ok, _} = Authorization.create_role(ctx.admin_scope, %{name: "Inner"})
        refute_received {:permissions_changed, ^id}
      end)

      assert_received {:permissions_changed, ^id}
    end

    test "does not warn at the top level", ctx do
      log = capture_log(fn -> Authorization.create_role(ctx.admin_scope, %{name: "Top"}) end)
      refute log =~ "outer transaction"
    end
  end

  describe "guard_last_owner/2" do
    test "refuses the only Owner holder and allows one of two", ctx do
      assert {:error, :last_owner} =
               Authorization.guard_last_owner(ctx.account.id, ctx.owner_au.id)

      assert :ok = Authorization.guard_last_owner(ctx.account.id, ctx.member_au.id)

      assign_role(ctx.admin_au, template(ctx.account, "owner"))
      assert :ok = Authorization.guard_last_owner(ctx.account.id, ctx.owner_au.id)
    end
  end

  describe "grant_to_template_roles/2" do
    test "adds the grant to every account's Member role once", ctx do
      other = account_fixture()

      assert :ok = Authorization.grant_to_template_roles("member", ["fixture:restricted"])
      assert :ok = Authorization.grant_to_template_roles("member", ["fixture:restricted"])

      for account <- [ctx.account, other] do
        role =
          account.id |> Authorization.template_role("member") |> Repo.preload(:role_permissions)

        assert Enum.count(Role.permission_names(role), &(&1 == "fixture:restricted")) == 1
      end

      admin =
        ctx.account.id |> Authorization.template_role("admin") |> Repo.preload(:role_permissions)

      refute "fixture:restricted" in Role.permission_names(admin)
    end

    test "increments lock_version only on roles that gained a grant", ctx do
      member = template(ctx.account, "member")
      admin = template(ctx.account, "admin")

      assert :ok = Authorization.grant_to_template_roles("member", ["fixture:restricted"])
      assert Repo.get!(Role, member.id).lock_version == member.lock_version + 1
      assert Repo.get!(Role, admin.id).lock_version == admin.lock_version

      assert :ok = Authorization.grant_to_template_roles("member", ["fixture:restricted"])
      assert Repo.get!(Role, member.id).lock_version == member.lock_version + 1

      assert {:error, :stale} =
               Authorization.update_role(ctx.owner_scope, member.id, %{name: "M"},
                 lock_version: member.lock_version
               )
    end

    test "raises for an unknown permission and for the owner template" do
      assert_raise ArgumentError, fn ->
        Authorization.grant_to_template_roles("member", ["nope:nope"])
      end

      assert_raise ArgumentError, fn ->
        Authorization.grant_to_template_roles("owner", ["fixture:restricted"])
      end
    end
  end
end
