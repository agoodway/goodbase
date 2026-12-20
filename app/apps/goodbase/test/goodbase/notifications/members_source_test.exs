defmodule GoodBase.Notifications.MembersSourceTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Accounts, Authorization, Notifications}
  alias GoodBase.Notifications.Notification
  alias GoodBase.Notifications.Sources.Members

  setup do
    account = account_fixture(%{name: "Acme"})
    [owner, admin, member] = for _ <- 1..3, do: user_fixture()
    account_user_fixture(owner, account, :owner)
    account_user_fixture(admin, account, :admin)
    member_au = account_user_fixture(member, account, :member)

    %{
      account: account,
      owner: owner,
      admin: admin,
      member: member,
      member_au: member_au,
      admin_scope: account_scope_fixture(admin, account)
    }
  end

  defp kinds_by_user(account) do
    Repo.all(
      from n in Notification, where: n.account_id == ^account.id, select: {n.user_id, n.kind}
    )
  end

  defp rendered(user, account, kind) do
    {:ok, [item]} =
      Notifications.list_notifications(account_scope_fixture(user, account), kind: kind)

    item.rendered
  end

  test "inviting notifies the new user and the other inviters", ctx do
    {:ok, au} = Accounts.invite_user_to_account(ctx.admin_scope, "new@example.com", [])

    assert Enum.sort(kinds_by_user(ctx.account)) ==
             Enum.sort([{au.user_id, "members:added"}, {ctx.owner.id, "members:joined"}])

    assert rendered(au.user, ctx.account, "members:added") == %{
             title: "You were added to Acme",
             body: nil,
             path: "/dashboard/accounts/#{ctx.account.slug}"
           }

    assert rendered(ctx.owner, ctx.account, "members:joined") == %{
             title: "new@example.com joined Acme",
             body: nil,
             path: "/dashboard/accounts/#{ctx.account.slug}/users"
           }
  end

  test "a failed invite notifies no one", ctx do
    assert {:error, _} =
             Accounts.invite_user_to_account(ctx.admin_scope, ctx.member.email, [])

    assert kinds_by_user(ctx.account) == []
  end

  test "changing roles notifies the target with the new role names", ctx do
    admin_role = Authorization.template_role(ctx.account.id, "admin")
    member_role = Authorization.template_role(ctx.account.id, "member")

    {:ok, _} =
      Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
        member_role.id,
        admin_role.id
      ])

    assert kinds_by_user(ctx.account) == [{ctx.member.id, "members:roles_changed"}]

    assert rendered(ctx.member, ctx.account, "members:roles_changed").body ==
             "You now hold: Admin, Member."

    {:ok, _} =
      Authorization.set_member_roles(ctx.admin_scope, ctx.member_au.id, [
        member_role.id,
        admin_role.id
      ])

    assert length(kinds_by_user(ctx.account)) == 1
  end

  test "changing your own roles does not notify you", ctx do
    admin_au = Repo.get_by!(GoodBase.Accounts.AccountUser, user_id: ctx.admin.id)
    admin_role = Authorization.template_role(ctx.account.id, "admin")
    member_role = Authorization.template_role(ctx.account.id, "member")

    {:ok, _} =
      Authorization.set_member_roles(ctx.admin_scope, admin_au.id, [admin_role.id, member_role.id])

    assert kinds_by_user(ctx.account) == []
  end

  test "joined has no link for a reader who cannot see members" do
    %{user: user, account: account, role: _} =
      member_with_custom_role(permissions: ["members:invite"])

    notification = %Notification{kind: "members:joined", params: %{"email" => "x@example.com"}}

    assert Members.render(
             notification,
             account_scope_fixture(user, account)
           ).path == nil
  end

  test "render falls back on missing params", ctx do
    scope = account_scope_fixture(ctx.owner, ctx.account)
    source = Members

    assert source.render(%Notification{kind: "members:joined", params: %{}}, scope).title ==
             "Someone joined the account"

    assert source.render(%Notification{kind: "members:roles_changed", params: %{}}, scope).body ==
             nil
  end
end
