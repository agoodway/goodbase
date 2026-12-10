defmodule GoodBase.AccountMembersTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts
  alias GoodBase.Authorization

  setup do
    account = account_fixture(%{name: "Zulu Corp"})
    owner = user_fixture()
    owner_au = account_user_fixture(owner, account, :owner)
    admin = user_fixture()
    admin_au = account_user_fixture(admin, account, :admin)
    member = user_fixture()
    member_au = account_user_fixture(member, account, :member)

    %{
      account: account,
      owner: owner,
      owner_au: owner_au,
      admin_au: admin_au,
      member_au: member_au,
      owner_scope: account_scope_fixture(owner, account),
      admin_scope: account_scope_fixture(admin, account),
      member_scope: account_scope_fixture(member, account)
    }
  end

  defp role_key(account, key), do: Authorization.template_role(account.id, key)

  defp member_count(account), do: length(Accounts.list_account_members(account.id))

  describe "list_account_members/1" do
    test "returns members with their users and roles loaded", ctx do
      members = Accounts.list_account_members(ctx.account.id)
      assert length(members) == 3

      owner = Enum.find(members, &(&1.id == ctx.owner_au.id))
      assert owner.user.email == ctx.owner.email
      assert [%{template_key: "owner"}] = owner.roles
    end

    test "orders each member's roles like list_roles/1", ctx do
      custom = role_fixture(ctx.account, %{name: "Aardvark"})
      assign_role(ctx.admin_au, custom)
      assign_role(ctx.admin_au, role_key(ctx.account, "member"))

      member =
        ctx.account.id
        |> Accounts.list_account_members()
        |> Enum.find(&(&1.id == ctx.admin_au.id))

      assert Enum.map(member.roles, & &1.name) == ["Admin", "Member", "Aardvark"]
    end
  end

  describe "list_account_members/2" do
    setup ctx do
      # Joined times a second apart, in the order owner, admin, member.
      for {au, offset} <- [{ctx.owner_au, 0}, {ctx.admin_au, 1}, {ctx.member_au, 2}] do
        at = DateTime.add(~U[2026-01-01 00:00:00Z], offset)

        GoodBase.Repo.update_all(from(a in GoodBase.Accounts.AccountUser, where: a.id == ^au.id),
          set: [inserted_at: at]
        )
      end

      :ok
    end

    defp ids(members), do: Enum.map(members, & &1.id)

    test "filters by email: contains ignoring case, or exactly", ctx do
      admin_email = GoodBase.Repo.preload(ctx.admin_au, :user).user.email
      fragment = admin_email |> String.split("@") |> hd() |> String.upcase()

      assert ids(Accounts.list_account_members(ctx.account.id, email: {:contains, fragment})) ==
               [ctx.admin_au.id]

      assert ids(Accounts.list_account_members(ctx.account.id, email: {:eq, admin_email})) ==
               [ctx.admin_au.id]

      # Emails are citext, so an exact match ignores case too, but is still whole.
      upper =
        Accounts.list_account_members(ctx.account.id, email: {:eq, String.upcase(admin_email)})

      assert ids(upper) == [ctx.admin_au.id]
      assert Accounts.list_account_members(ctx.account.id, email: {:eq, fragment}) == []
    end

    test "treats % and _ in a contains filter literally", ctx do
      assert Accounts.list_account_members(ctx.account.id, email: {:contains, "%"}) == []
      assert Accounts.list_account_members(ctx.account.id, email: {:contains, "_"}) == []
      assert length(Accounts.list_account_members(ctx.account.id, email: {:contains, ""})) == 3
    end

    test "filters by role", ctx do
      custom = role_fixture(ctx.account)
      assign_role(ctx.member_au, custom)
      assign_role(ctx.owner_au, role_key(ctx.account, "admin"))

      assert ids(Accounts.list_account_members(ctx.account.id, role_id: custom.id)) ==
               [ctx.member_au.id]

      admins =
        Accounts.list_account_members(ctx.account.id, role_id: role_key(ctx.account, "admin").id)

      assert ids(admins) == [ctx.owner_au.id, ctx.admin_au.id]
      # The filter picks members; each still shows every role it holds.
      assert ctx.owner_au.id
             |> then(fn id -> Enum.find(admins, &(&1.id == id)) end)
             |> Map.fetch!(:roles)
             |> length() == 2
    end

    test "sorts by joined or email, either way", ctx do
      assert ids(Accounts.list_account_members(ctx.account.id, sort: {:joined, :desc})) ==
               [ctx.member_au.id, ctx.admin_au.id, ctx.owner_au.id]

      by_email =
        [ctx.owner_au, ctx.admin_au, ctx.member_au]
        |> GoodBase.Repo.preload(:user)
        |> Enum.sort_by(&String.downcase(&1.user.email))
        |> ids()

      assert ids(Accounts.list_account_members(ctx.account.id, sort: {:email, :asc})) == by_email

      assert ids(Accounts.list_account_members(ctx.account.id, sort: {:email, :desc})) ==
               Enum.reverse(by_email)

      assert ids(Accounts.list_account_members(ctx.account.id, [])) ==
               [ctx.owner_au.id, ctx.admin_au.id, ctx.member_au.id]
    end

    test "never lists another account's members", ctx do
      other = account_fixture()
      account_user_fixture(user_fixture(), other, :member)
      role = role_key(other, "member")

      assert Accounts.list_account_members(ctx.account.id, role_id: role.id) == []
    end
  end

  describe "get_account_member/2" do
    test "returns a member of the account", ctx do
      assert {:ok, member} = Accounts.get_account_member(ctx.account.id, ctx.member_au.id)
      assert member.id == ctx.member_au.id
    end

    test "is :not_found for another account's member and for a non-UUID", ctx do
      other_au = account_user_fixture(user_fixture(), account_fixture(), :member)

      assert {:error, :not_found} = Accounts.get_account_member(ctx.account.id, other_au.id)
      assert {:error, :not_found} = Accounts.get_account_member(ctx.account.id, "not-a-uuid")
    end
  end

  describe "invite_user_to_account/3" do
    test "an admin adds an existing user with the Member role", ctx do
      user = user_fixture()
      member_role = role_key(ctx.account, "member")

      assert {:ok, au} =
               Accounts.invite_user_to_account(ctx.admin_scope, user.email, [member_role.id])

      assert au.user.id == user.id

      assert [%{id: member_role_id}] =
               ctx.account.id
               |> Accounts.list_account_members()
               |> Enum.find(&(&1.id == au.id))
               |> Map.get(:roles)

      assert member_role_id == member_role.id
      assert {:ok, %{permissions: perms}} = Authorization.resolve(user, ctx.account)
      assert MapSet.member?(perms, "members:view")
    end

    test "registers an unknown email", ctx do
      email = unique_user_email()
      assert {:ok, au} = Accounts.invite_user_to_account(ctx.admin_scope, email, [])
      assert au.user.email == email
      assert Accounts.get_user_by_email(email)
    end

    test "an admin cannot add someone as Owner", ctx do
      user = user_fixture()
      owner_role = role_key(ctx.account, "owner")

      assert {:error, :unauthorized} =
               Accounts.invite_user_to_account(ctx.admin_scope, user.email, [owner_role.id])

      assert member_count(ctx.account) == 3
    end

    test "an owner can add another owner", ctx do
      user = user_fixture()
      owner_role = role_key(ctx.account, "owner")

      assert {:ok, _} =
               Accounts.invite_user_to_account(ctx.owner_scope, user.email, [owner_role.id])

      assert {:ok, %{owner?: true}} = Authorization.resolve(user, ctx.account)
    end

    test "with members:invite but not members:assign_roles, adds a user with no roles and rejects role ids",
         ctx do
      role = role_fixture(ctx.account, %{permissions: ["members:view", "members:invite"]})
      inviter = user_fixture()
      inviter_au = account_user_fixture(inviter, ctx.account, :member)
      Authorization.assign_initial_roles(inviter_au, [role])
      # drop the Member role so only the custom one applies
      {:ok, _} =
        Authorization.set_member_roles(ctx.owner_scope, inviter_au.id, [role.id])

      scope = account_scope_fixture(inviter, ctx.account)
      member_role = role_key(ctx.account, "member")

      assert {:error, :unauthorized} =
               Accounts.invite_user_to_account(scope, user_fixture().email, [member_role.id])

      email = unique_user_email()
      assert {:ok, au} = Accounts.invite_user_to_account(scope, email, [])

      assert Accounts.list_account_members(ctx.account.id)
             |> Enum.find(&(&1.id == au.id))
             |> Map.get(:roles) == []
    end

    test "a member cannot invite", ctx do
      email = unique_user_email()

      assert {:error, :unauthorized} =
               Accounts.invite_user_to_account(ctx.member_scope, email, [])

      assert member_count(ctx.account) == 3
      assert Accounts.get_user_by_email(email) == nil
    end

    test "an already-member email returns the membership changeset", ctx do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Accounts.invite_user_to_account(ctx.admin_scope, ctx.owner.email, [])

      assert {_, opts} = changeset.errors[:user_id]
      assert opts[:constraint] == :unique
    end

    test "an invalid email returns the user changeset and stores nothing", ctx do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Accounts.invite_user_to_account(ctx.admin_scope, "not an email", [])

      assert changeset.errors[:email]
      assert member_count(ctx.account) == 3
    end

    test "a role id of another account is :not_found", ctx do
      other = account_fixture()
      foreign = role_key(other, "member")
      email = unique_user_email()

      assert {:error, :not_found} =
               Accounts.invite_user_to_account(ctx.admin_scope, email, [foreign.id])

      assert Accounts.get_user_by_email(email) == nil
    end
  end

  describe "delete_account_member/2" do
    test "an admin removes a member", ctx do
      assert :ok = Accounts.delete_account_member(ctx.admin_scope, ctx.member_au.id)
      assert member_count(ctx.account) == 2
    end

    test "removing a member deletes their notification data in that account only",
         ctx do
      member = GoodBase.Repo.preload(ctx.member_au, :user).user
      other_account = account_fixture()
      account_user_fixture(member, other_account)

      for account <- [ctx.account, other_account] do
        GoodBase.NotificationsFixtures.notification_fixture(member, account)

        {:ok, _} =
          GoodBase.Notifications.update_preferences(account_scope_fixture(member, account), [
            %{kind: "fixture:ping", channel: :email, delivery: :off}
          ])

        {:ok, _} =
          GoodBase.Notifications.update_digest_schedule(account_scope_fixture(member, account), %{
            "enabled" => false
          })
      end

      assert :ok = Accounts.delete_account_member(ctx.admin_scope, ctx.member_au.id)

      counts =
        for schema <- [
              GoodBase.Notifications.Notification,
              GoodBase.Notifications.Preference,
              GoodBase.Notifications.DigestSchedule
            ],
            account <- [ctx.account, other_account] do
          GoodBase.Repo.aggregate(
            from(r in schema, where: r.user_id == ^member.id and r.account_id == ^account.id),
            :count
          )
        end

      assert counts == [0, 1, 0, 1, 0, 1]
    end

    test "an admin cannot remove an owner, even when another owner remains", ctx do
      other = user_fixture()
      other_au = account_user_fixture(other, ctx.account, :owner)

      assert {:error, :unauthorized} =
               Accounts.delete_account_member(ctx.admin_scope, other_au.id)

      assert {:error, :unauthorized} =
               Accounts.delete_account_member(ctx.admin_scope, ctx.owner_au.id)
    end

    test "an owner removes another owner", ctx do
      other_au = account_user_fixture(user_fixture(), ctx.account, :owner)
      assert :ok = Accounts.delete_account_member(ctx.owner_scope, other_au.id)
    end

    test "nobody removes themselves", ctx do
      assert {:error, :self} = Accounts.delete_account_member(ctx.admin_scope, ctx.admin_au.id)
      assert {:error, :self} = Accounts.delete_account_member(ctx.owner_scope, ctx.owner_au.id)
    end

    test "the only owner cannot be removed by anyone", ctx do
      assert {:error, :unauthorized} =
               Accounts.delete_account_member(ctx.admin_scope, ctx.owner_au.id)

      assert {:error, :self} = Accounts.delete_account_member(ctx.owner_scope, ctx.owner_au.id)
      assert member_count(ctx.account) == 3
    end

    test "a member cannot remove anyone", ctx do
      assert {:error, :unauthorized} =
               Accounts.delete_account_member(ctx.member_scope, ctx.admin_au.id)
    end

    test "an id of another account's member, or a non-UUID, is :not_found", ctx do
      other_au = account_user_fixture(user_fixture(), account_fixture(), :member)

      for id <- [other_au.id, Ecto.UUID.generate(), "not-a-uuid"] do
        assert {:error, :not_found} = Accounts.delete_account_member(ctx.admin_scope, id)
      end
    end

    test "broadcasts permissions_changed", ctx do
      Authorization.subscribe(ctx.account.id)
      account_id = ctx.account.id
      assert :ok = Accounts.delete_account_member(ctx.admin_scope, ctx.member_au.id)
      assert_receive {:permissions_changed, ^account_id}
    end
  end

  describe "list_user_accounts/1" do
    test "returns the user's active accounts by name", ctx do
      alpha = account_fixture(%{name: "Alpha"})
      account_user_fixture(ctx.owner, alpha, :member)
      suspended = account_fixture(%{name: "Gone", status: :suspended})
      account_user_fixture(ctx.owner, suspended)

      assert [first, second] = Accounts.list_user_accounts(ctx.owner)
      assert first.id == alpha.id
      assert second.id == ctx.account.id
    end
  end
end
