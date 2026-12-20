defmodule GoodBase.AuthorizationAccountPermissionsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias GoodBase.{AccountContext, Accounts, Audit, Authorization, FeatureFlags}
  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Authorization.{AccountPermission, Catalog, RolePermission, Rule}

  defp member_of(account, role_key) do
    user = user_fixture()
    account_user = account_user_fixture(user, account, role_key)
    {user, account_user}
  end

  defp preloaded(account, key),
    do: account.id |> Authorization.template_role(key) |> Repo.preload(:role_permissions)

  describe "allowed_permissions/1 and resolve/2" do
    test "defaults to :all and caps both owners and members in :custom mode" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      {admin, _} = member_of(account, :admin)
      {member, _} = member_of(account, :member)

      assert account.permission_mode == :all
      assert Authorization.allowed_permissions(account) == Catalog.names()

      allowed = ["members:view", "roles:view", "roles:manage"]
      assert {:ok, updated} = Authorization.set_account_permissions(account, :custom, allowed)
      assert updated.permission_mode == :custom
      assert Authorization.allowed_permissions(updated) == MapSet.new(allowed)

      assert {:ok, owner_resolved} = Authorization.resolve(owner, updated)
      assert owner_resolved.owner?
      assert owner_resolved.permissions == MapSet.new(allowed)
      assert owner_resolved.allowed_permissions == MapSet.new(allowed)

      assert {:ok, admin_resolved} = Authorization.resolve(admin, updated)
      assert admin_resolved.permissions == MapSet.new(allowed)
      refute "mcp:connect" in admin_resolved.permissions

      assert {:ok, member_resolved} = Authorization.resolve(member, updated)
      assert member_resolved.permissions == MapSet.new(["members:view"])
    end

    test "authorize/2 and permission_transaction/3 read permission_mode fresh from Postgres" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      stale_scope = account_scope_fixture(owner, account)
      assert stale_scope.account.permission_mode == :all
      assert Authorization.can?(stale_scope, "mcp:connect")

      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])

      assert {:error, :unauthorized} = Authorization.authorize(stale_scope, "mcp:connect")

      assert {:error, :unauthorized} =
               Authorization.permission_transaction(stale_scope, "mcp:connect", fn _ ->
                 {:ok, :should_not_run}
               end)

      assert {:ok, :ran} =
               Authorization.permission_transaction(stale_scope, "members:view", fn _ ->
                 {:ok, :ran}
               end)
    end

    test "soft masking preserves role_permissions rows and restores them when re-enabled" do
      account = account_fixture()
      {admin, _} = member_of(account, :admin)
      custom_role = role_fixture(account, %{permissions: ["members:view", "mcp:connect"]})
      {custom_user, custom_au} = member_of(account, :member)
      :ok = assign_role(custom_au, custom_role)

      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])
      assert {:ok, admin_res} = Authorization.resolve(admin, account)
      refute "mcp:connect" in admin_res.permissions
      assert {:ok, custom_res} = Authorization.resolve(custom_user, account)
      refute "mcp:connect" in custom_res.permissions

      assert Repo.exists?(
               from rp in RolePermission,
                 where: rp.role_id == ^custom_role.id and rp.permission == "mcp:connect"
             )

      {:ok, _} =
        Authorization.set_account_permissions(account, :custom, ["members:view", "mcp:connect"])

      assert {:ok, admin_res} = Authorization.resolve(admin, account)
      assert "mcp:connect" in admin_res.permissions
      assert {:ok, custom_res} = Authorization.resolve(custom_user, account)
      assert "mcp:connect" in custom_res.permissions

      {:ok, back_to_all} = Authorization.set_account_permissions(account, :all)
      assert back_to_all.permission_mode == :all

      refute Repo.exists?(from ap in AccountPermission, where: ap.account_id == ^account.id)
    end

    test "grant_to_template_roles/2 stays masked on :custom accounts until allowlisted" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      {admin, _} = member_of(account, :admin)

      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])
      :ok = Authorization.grant_to_template_roles("admin", ["fixture:restricted"])

      assert {:ok, owner_res} = Authorization.resolve(owner, account)
      assert {:ok, admin_res} = Authorization.resolve(admin, account)
      refute "fixture:restricted" in owner_res.permissions
      refute "fixture:restricted" in admin_res.permissions

      {:ok, _} =
        Authorization.set_account_permissions(account, :custom, [
          "members:view",
          "fixture:restricted"
        ])

      assert {:ok, owner_res} = Authorization.resolve(owner, account)
      assert {:ok, admin_res} = Authorization.resolve(admin, account)
      assert "fixture:restricted" in owner_res.permissions
      assert "fixture:restricted" in admin_res.permissions
    end

    test "ignores stored account_permissions that left the catalog" do
      account = account_fixture()
      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])
      Repo.insert!(%AccountPermission{account_id: account.id, permission: "gone:removed"})

      assert Authorization.allowed_permissions(account) == MapSet.new(["members:view"])
    end
  end

  describe "covers_role?/2, role writes, and member_user_ids/3" do
    test "covers_role?/2 preserves soft-masked grant requirements to prevent privilege escalation" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      {admin, _} = member_of(account, :admin)

      owner_all_scope = account_scope_fixture(owner, account)

      {:ok, limited_role} =
        Authorization.create_role(owner_all_scope, %{
          "name" => "Assigner",
          "permissions" => ["members:view", "members:assign_roles", "roles:manage"]
        })

      {limited_user, _} = member_of(account, :member)
      limited_au = Accounts.get_account_user(limited_user, account)
      {:ok, _} = Authorization.set_member_roles(owner_all_scope, limited_au.id, [limited_role.id])

      {:ok, _} =
        Authorization.set_account_permissions(account, :custom, [
          "members:view",
          "members:assign_roles",
          "roles:view",
          "roles:manage"
        ])

      owner_scope = account_scope_fixture(owner, account)
      admin_scope = account_scope_fixture(admin, account)
      limited_scope = account_scope_fixture(limited_user, account)
      member_role = preloaded(account, "member")
      admin_role = preloaded(account, "admin")

      assert Authorization.covers_role?(owner_scope, member_role)
      assert Authorization.covers_role?(owner_scope, admin_role)
      assert Authorization.covers_role?(admin_scope, member_role)
      assert Authorization.covers_role?(admin_scope, admin_role)

      refute Authorization.covers_role?(limited_scope, admin_role)

      assert {:error, :unauthorized} =
               Authorization.set_member_roles(limited_scope, limited_au.id, [admin_role.id])
    end

    test "Rule.permitted?/2 enforces custom account allowlists for owners" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)

      {:ok, _} =
        Authorization.set_account_permissions(account, :custom, ["members:view", "mcp:connect"])

      owner_scope = account_scope_fixture(owner, account)
      assert owner_scope.owner?

      assert Rule.permitted?(Rule.new("mcp", :read, "members:view"), owner_scope)
      refute Rule.permitted?(Rule.new("mcp", :write, "members:invite"), owner_scope)
    end

    test "create_role/2 rejects disallowed permissions and update_role/4 preserves soft-masked rows when permissions are edited" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)

      admin_role = preloaded(account, "admin")
      Repo.insert!(%RolePermission{role_id: admin_role.id, permission: "gone:retired"})

      assert Map.has_key?(Authorization.role_permission_counts(account.id), "mcp:connect")
      refute Map.has_key?(Authorization.role_permission_counts(account.id), "gone:retired")

      {:ok, _} =
        Authorization.set_account_permissions(account, :custom, [
          "members:view",
          "roles:view",
          "roles:manage"
        ])

      owner_scope = account_scope_fixture(owner, account)

      assert {:error, :unauthorized} =
               Authorization.create_role(owner_scope, %{
                 "name" => "MCP Role",
                 "permissions" => ["members:view", "mcp:connect"]
               })

      assert {:ok, role} =
               Authorization.create_role(owner_scope, %{
                 "name" => "Viewer",
                 "permissions" => ["members:view"]
               })

      assert {:error, :unauthorized} =
               Authorization.update_role(owner_scope, role.id, %{
                 "name" => "Viewer",
                 "permissions" => ["members:view", "mcp:connect"]
               })

      assert {:ok, updated} =
               Authorization.update_role(owner_scope, admin_role.id, %{
                 "name" => "Account Admin",
                 "permissions" => ["members:view", "roles:view"]
               })

      assert updated.name == "Account Admin"

      saved_names =
        updated
        |> Repo.preload(:role_permissions, force: true)
        |> Map.fetch!(:role_permissions)
        |> Enum.map(& &1.permission)

      assert "members:view" in saved_names
      assert "roles:view" in saved_names
      assert "mcp:connect" in saved_names
      refute "roles:manage" in saved_names
      refute "gone:retired" in saved_names
    end

    test "member_user_ids/3 returns empty for disallowed permissions even for owners" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      {admin, _} = member_of(account, :admin)

      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])

      assert Authorization.member_user_ids(account.id, [owner.id, admin.id], "members:view") ==
               MapSet.new([owner.id, admin.id])

      assert Authorization.member_user_ids(account.id, [owner.id, admin.id], "mcp:connect") ==
               MapSet.new()
    end

    test "allowed_grouped/1 omits features with no allowed permissions" do
      account = account_fixture()
      {:ok, _} = Authorization.set_account_permissions(account, :custom, ["members:view"])

      grouped = Authorization.allowed_grouped(account)
      assert [{GoodBase.Authorization.Features.Members, [perm]}] = grouped
      assert perm.name == "members:view"
    end
  end

  describe "update_account_permissions/4" do
    setup do
      previous = Application.get_env(:goodbase, Audit)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:goodbase, Audit, previous),
          else: Application.delete_env(:goodbase, Audit)
      end)

      :ok
    end

    test "requires a non-impersonating superadmin, validates inputs, audits, and broadcasts" do
      account = account_fixture()
      regular = user_fixture()
      superadmin = superadmin_fixture()

      assert {:error, :unauthorized} =
               Authorization.update_account_permissions(
                 Scope.for_user(regular),
                 account.id,
                 :custom,
                 ["members:view"]
               )

      assert {:error, :unauthorized} =
               Authorization.update_account_permissions(nil, account.id, :custom, ["members:view"])

      assert {:error, :not_found} =
               Authorization.update_account_permissions(
                 Scope.for_user(superadmin),
                 "not-a-uuid",
                 :custom,
                 []
               )

      assert {:error, :invalid_mode} =
               Authorization.update_account_permissions(
                 Scope.for_user(superadmin),
                 account.id,
                 :bogus,
                 []
               )

      assert {:error, :invalid_permissions} =
               Authorization.update_account_permissions(
                 Scope.for_user(superadmin),
                 account.id,
                 :custom,
                 ["not:real"]
               )

      Application.put_env(:goodbase, Audit,
        api_key: "test-key",
        base_url: "https://goodaudit.test",
        req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end]
      )

      :ok = Authorization.subscribe(account.id)

      assert {:ok, %Account{permission_mode: :custom}} =
               Authorization.update_account_permissions(
                 Scope.for_user(superadmin),
                 account.id,
                 :custom,
                 ["members:view"]
               )

      account_id = account.id
      assert_receive {:permissions_changed, ^account_id}

      entries =
        Repo.all(
          from r in "runs",
            prefix: "pgflow",
            where: r.flow_slug == "audit_deliver",
            select: r.input
        )
        |> Enum.map(& &1["entry"])
        |> Enum.filter(&(&1["action"] == "account.permissions_updated"))

      assert [entry] = entries
      assert entry["actor_id"] == superadmin.id
      assert entry["external_tenant_id"] == account.id
      assert entry["resource_type"] == "account"
      assert entry["resource_id"] == account.id
      assert entry["metadata"]["previous_mode"] == "all"
      assert entry["metadata"]["mode"] == "custom"
      assert "mcp:connect" in entry["metadata"]["removed"]
    end
  end

  describe "Accounts admin queries" do
    test "list_accounts_admin/1 filters by query, status, and permission_mode and ignores stale catalog rows" do
      tag = "admacc#{System.unique_integer([:positive])}"
      active = account_fixture(%{name: "Alpha #{tag}", slug: "alpha-#{tag}"})

      suspended =
        account_fixture(%{name: "Beta #{tag}", slug: "beta-#{tag}", status: :suspended})

      account_user_fixture(user_fixture(), active, :owner)
      account_user_fixture(user_fixture(), active, :member)

      {:ok, _} = Authorization.set_account_permissions(suspended, :custom, ["members:view"])
      Repo.insert!(%AccountPermission{account_id: suspended.id, permission: "gone:stale"})

      all_rows = Accounts.list_accounts_admin(query: tag)
      assert Enum.map(all_rows, & &1.account.id) == [active.id, suspended.id]

      [active_row, suspended_row] = all_rows
      assert active_row.member_count == 2
      assert active_row.allowed_permission_count == MapSet.size(Catalog.names())
      assert suspended_row.member_count == 0
      assert suspended_row.allowed_permission_count == 1

      assert [%{account: %{id: active_id}}] =
               Accounts.list_accounts_admin(query: "alpha-#{tag}", status: :active)

      assert active_id == active.id

      assert [%{account: %{id: suspended_id}}] =
               Accounts.list_accounts_admin(query: tag, permission_mode: :custom)

      assert suspended_id == suspended.id
    end

    test "get_account_admin/1 returns counts or :not_found" do
      account = account_fixture()
      account_user_fixture(user_fixture(), account, :owner)

      assert {:ok, summary} = Accounts.get_account_admin(account.id)
      assert summary.account.id == account.id
      assert summary.member_count == 1
      assert summary.role_count == 3

      assert {:error, :not_found} = Accounts.get_account_admin("bad")
      assert {:error, :not_found} = Accounts.get_account_admin(Ecto.UUID.generate())
    end
  end

  describe "account status suspension and reactivation" do
    test "suspending blocks AccountContext and Authorization immediately, logs audit, broadcasts, and reactivating restores access" do
      account = account_fixture()
      {owner, _} = member_of(account, :owner)
      superadmin = superadmin_fixture()
      non_superadmin = user_fixture()

      {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)

      assert {:error, :unauthorized} =
               Accounts.update_account_status(
                 Scope.for_user(non_superadmin),
                 account.id,
                 :suspended
               )

      assert {:error, :not_found} =
               Accounts.update_account_status(
                 Scope.for_user(superadmin),
                 "not-a-uuid",
                 :suspended
               )

      assert {:error, :invalid_status} =
               Accounts.update_account_status(Scope.for_user(superadmin), account.id, :archived)

      previous_audit = Application.get_env(:goodbase, Audit)

      Application.put_env(:goodbase, Audit,
        api_key: "test-key",
        base_url: "https://goodaudit.test",
        req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end]
      )

      on_exit(fn ->
        if previous_audit,
          do: Application.put_env(:goodbase, Audit, previous_audit),
          else: Application.delete_env(:goodbase, Audit)
      end)

      :ok = Authorization.subscribe(account.id)

      assert {:ok, %Account{status: :suspended}} =
               Accounts.update_account_status(Scope.for_user(superadmin), account.id, :suspended)

      account_id = account.id
      assert_receive {:permissions_changed, ^account_id}

      assert {:ok, %Account{status: :suspended}} =
               Accounts.update_account_status(Scope.for_user(superadmin), account.id, :suspended)

      refute_receive {:permissions_changed, ^account_id}

      assert {:error, :not_found} = AccountContext.get_account_for_user(owner, account.id)

      assert {:error, :not_found} =
               AccountContext.get_account_for_user_by_slug(owner, account.slug)

      assert AccountContext.list_user_accounts(owner) == []
      assert {:error, :unauthorized} = Authorization.resolve(owner, account)
      assert {:error, :unauthorized} = Authorization.authorize(owner_scope, "members:view")

      assert {:ok, %Account{status: :active}} =
               Accounts.update_account_status(Scope.for_user(superadmin), account.id, :active)

      assert_receive {:permissions_changed, ^account_id}

      assert {:ok, _} = AccountContext.get_account_for_user(owner, account.id)
      assert {:ok, _} = Authorization.resolve(owner, account)
      assert {:ok, _} = Authorization.authorize(owner_scope, "members:view")

      actions =
        Repo.all(
          from r in "runs",
            prefix: "pgflow",
            where: r.flow_slug == "audit_deliver",
            select: r.input
        )
        |> Enum.map(& &1["entry"])
        |> Enum.filter(&(&1["resource_id"] == account.id))
        |> Enum.map(& &1["action"])

      assert "account.suspended" in actions
      assert "account.reactivated" in actions
    end
  end

  describe "FeatureFlags.list_flags_for_account/1" do
    test "reports per-account listing and effective state across global and scoped flags" do
      account = account_fixture()
      tag = System.unique_integer([:positive])

      {:ok, global_on} =
        FeatureFlags.create_flag(%{name: "global_on_#{tag}", enabled: true})

      {:ok, scoped_on} =
        FeatureFlags.create_flag(%{name: "scoped_on_#{tag}", enabled: false})

      {:ok, off_flag} =
        FeatureFlags.create_flag(%{name: "off_flag_#{tag}", enabled: false})

      assert {:ok, _} = FeatureFlags.add_account(scoped_on, account)

      rows =
        account.id
        |> FeatureFlags.list_flags_for_account()
        |> Map.new(&{&1.flag.id, &1})

      assert %{listed?: false, effective?: true} = rows[global_on.id]
      assert %{listed?: true, effective?: true} = rows[scoped_on.id]
      assert %{listed?: false, effective?: false} = rows[off_flag.id]
    end

    test "set_account_flag/4 re-verifies superadmin status against Postgres" do
      account = account_fixture()
      superadmin = superadmin_fixture()
      stale_scope = Scope.for_user(superadmin)

      {:ok, flag} =
        FeatureFlags.create_flag(%{
          name: "guarded_flag_#{System.unique_integer([:positive])}",
          enabled: false
        })

      assert {:ok, _} = FeatureFlags.set_account_flag(stale_scope, flag.id, account, true)
      assert FeatureFlags.enabled?(flag.name, account)

      {:ok, _} = Accounts.set_superadmin(superadmin, false)

      assert {:error, :unauthorized} =
               FeatureFlags.set_account_flag(stale_scope, flag.id, account, false)

      assert FeatureFlags.enabled?(flag.name, account)
    end
  end
end
