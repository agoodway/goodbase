defmodule GoodBaseWeb.NotificationUnsubscribeControllerTest do
  use GoodBaseWeb.ConnCase, async: true

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Notifications
  alias GoodBase.Repo
  alias GoodBaseWeb.NotificationLinks

  setup do
    %{user: user, account: account} = member_with_template_role("member")

    %{
      user: user,
      account: account,
      token: NotificationLinks.sign(user.id, account.id, "fixture:ping")
    }
  end

  defp email_pref(user, account, kind) do
    user
    |> account_scope_fixture(account)
    |> Notifications.preferences()
    |> Enum.find(&(&1.kind.name == kind))
    |> Map.fetch!(:email)
  end

  test "GET shows the confirm button and changes nothing", ctx do
    conn = get(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")
    html = html_response(conn, 200)

    assert html =~ "unsubscribe-confirm"
    assert html =~ "Ping"
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
  end

  test "POST turns off that kind's email in that account only", ctx do
    other_account = account_fixture()
    account_user_fixture(ctx.user, other_account)

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")

    assert html_response(conn, 200) =~ "unsubscribe-settings-link"

    assert email_pref(ctx.user, ctx.account, "fixture:ping") == %{
             delivery: :off,
             source: :override
           }

    assert email_pref(ctx.user, ctx.account, "members:roles_changed").source == :default
    assert email_pref(ctx.user, other_account, "fixture:ping").source == :default
  end

  test "a tampered token changes nothing", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    [payload, rest] = String.split(ctx.token, ".", parts: 2)
    tampered = String.reverse(payload) <> "." <> rest

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{tampered}")
    assert html_response(conn, 400) =~ "This link has expired"
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
    assert email_pref(other, ctx.account, "fixture:ping").source == :default
  end

  test "an expired token is refused", ctx do
    expired =
      Phoenix.Token.sign(
        GoodBaseWeb.Endpoint,
        "notification unsubscribe",
        %{"u" => ctx.user.id, "a" => ctx.account.id, "k" => "fixture:ping"},
        signed_at: System.system_time(:second) - 366 * 86_400
      )

    assert get(build_conn(), ~p"/notifications/unsubscribe/#{expired}") |> html_response(400)
    assert post(build_conn(), ~p"/notifications/unsubscribe/#{expired}") |> html_response(400)
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
  end

  test "a removed member's link is refused", ctx do
    Repo.delete_all(
      from(au in AccountUser,
        where: au.user_id == ^ctx.user.id and au.account_id == ^ctx.account.id
      )
    )

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")
    assert html_response(conn, 400) =~ "This link has expired"
  end

  test "the email's unsubscribe URL points here", ctx do
    url = NotificationLinks.unsubscribe_url(ctx.user.id, ctx.account.id, "fixture:ping")

    assert {:ok, {user_id, account_id, "fixture:ping"}} =
             url
             |> URI.parse()
             |> Map.fetch!(:path)
             |> Path.basename()
             |> NotificationLinks.verify()

    assert {user_id, account_id} == {ctx.user.id, ctx.account.id}
  end
end
