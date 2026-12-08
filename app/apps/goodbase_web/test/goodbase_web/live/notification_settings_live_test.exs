defmodule GoodBaseWeb.NotificationSettingsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Authorization
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.Notifications
  alias GoodBase.Repo

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture()
    account_user_fixture(user, account, :member)

    %{
      account: account,
      path: ~p"/dashboard/accounts/#{account.slug}/settings/notifications"
    }
  end

  defp pref(ctx, kind) do
    ctx.user
    |> account_scope_fixture(ctx.account)
    |> Notifications.preferences()
    |> Enum.find(&(&1.kind.name == kind))
  end

  test "lists every kind grouped by source", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    assert has_element?(view, "#notification-source-members #kind-members-added")
    assert has_element?(view, "#notification-source-fixture #kind-fixture-ping")
    assert has_element?(view, "#kind-fixture-ping-email-source", "Default")
  end

  test "changing email saves at once and shows Custom", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    view |> form("#kind-fixture-ping-email-form", %{"email" => "off"}) |> render_change()

    assert has_element?(view, "#kind-fixture-ping-email-source", "Custom")
    assert has_element?(view, "#kind-fixture-ping-reset")
    assert pref(ctx, "fixture:ping").email == %{delivery: :off, source: :override}
  end

  test "the in-app switch saves, and reset restores both defaults", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    view |> element("#kind-fixture-ping-in-app") |> render_click()
    assert pref(ctx, "fixture:ping").in_app == %{delivery: :off, source: :override}

    view |> element("#kind-fixture-ping-reset") |> render_click()
    assert pref(ctx, "fixture:ping").in_app == %{delivery: :immediate, source: :default}
    refute has_element?(view, "#kind-fixture-ping-reset")
    assert has_element?(view, "#kind-fixture-ping-in-app-source", "Default")
  end

  test "kinds the roles don't allow are locked with an explanation", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    assert has_element?(view, "#kind-members-joined[data-locked]")
    assert has_element?(view, "#kind-members-joined-email[disabled]")
    assert has_element?(view, "#kind-members-joined-in-app[disabled]")

    assert has_element?(
             view,
             "#kind-members-joined-email[aria-describedby='kind-members-joined-locked']"
           )

    assert has_element?(view, "#kind-members-joined-locked", "Your roles don't include")
    refute has_element?(view, "#kind-fixture-ping[data-locked]")
    refute has_element?(view, "#notification-settings-none")
  end

  test "a role gaining the permission unlocks the kind live", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#kind-members-joined[data-locked]")

    member_role = Authorization.template_role(ctx.account.id, "member")
    now = DateTime.utc_now(:second)

    Repo.insert_all(RolePermission, [
      %{
        id: Ecto.UUID.generate(),
        role_id: member_role.id,
        permission: "members:invite",
        inserted_at: now,
        updated_at: now
      }
    ])

    Phoenix.PubSub.broadcast(
      GoodBase.PubSub,
      Authorization.permissions_topic(ctx.account.id),
      {:permissions_changed, ctx.account.id}
    )

    _ = render(view)
    refute has_element?(view, "#kind-members-joined[data-locked]")
  end

  test "a member with no roles sees the gated kinds locked", %{conn: conn} do
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, nil)

    {:ok, view, _html} =
      conn
      |> log_in_user(user)
      |> live(~p"/dashboard/accounts/#{account.slug}/settings/notifications")

    assert has_element?(view, "#kind-members-joined[data-locked]")
    refute has_element?(view, "#kind-fixture-ping[data-locked]")
  end

  test "a forged change of a locked kind still stores the override", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    render_hook(view, "set_email", %{"kind" => "members:joined", "email" => "off"})
    assert pref(ctx, "members:joined").email == %{delivery: :off, source: :override}
  end

  test "a forged unknown kind shows an error and does not crash", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    assert render_hook(view, "set_email", %{"kind" => "nope:nope", "email" => "off"}) =~
             "That setting could not be saved."

    assert render_hook(view, "reset", %{"kind" => "nope:nope"}) =~
             "That setting could not be saved."
  end

  test "the user menu links to the page", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/accounts/#{ctx.account.slug}")

    assert has_element?(
             view,
             "#dashboard-notification-settings-link[href='#{ctx.path}']"
           )
  end
end
