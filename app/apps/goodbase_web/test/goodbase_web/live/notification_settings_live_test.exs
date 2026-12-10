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

  describe "email digest" do
    defp stored_digest(ctx),
      do:
        Repo.get_by(GoodBase.Notifications.DigestSchedule,
          account_id: ctx.account.id,
          user_id: ctx.user.id
        )

    test "viewing and editing write nothing", ctx do
      {:ok, view, _html} = live(ctx.conn, ctx.path)

      assert has_element?(view, "#digest-inactive", "Not active yet")
      refute has_element?(view, "#digest-weekday")

      view |> form("#digest-form", digest: %{cadence: "weekly"}) |> render_change()

      assert has_element?(view, "#digest-weekday")
      assert stored_digest(ctx) == nil
    end

    test "the browser's time zone is preselected", ctx do
      {:ok, view, _html} =
        ctx.conn
        |> put_connect_params(%{"time_zone" => "Europe/Paris"})
        |> live(ctx.path)

      assert has_element?(view, ~s|#digest-time-zone option[value="Europe/Paris"][selected]|)
    end

    test "an unknown browser time zone falls back to UTC", ctx do
      {:ok, view, _html} =
        ctx.conn
        |> put_connect_params(%{"time_zone" => "Mars/Olympus"})
        |> live(ctx.path)

      assert has_element?(view, ~s|#digest-time-zone option[value="Etc/UTC"][selected]|)
      refute render(view) =~ "Mars/Olympus"
    end

    test "an account or user time zone preference takes precedence over the browser zone", %{
      conn: conn
    } do
      account = account_fixture(%{time_zone: "America/Chicago"})
      user = user_fixture()
      account_user_fixture(user, account, :member)
      path = ~p"/dashboard/accounts/#{account.slug}/settings/notifications"

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> put_connect_params(%{"time_zone" => "Europe/Paris"})
        |> live(path)

      assert has_element?(view, ~s|#digest-time-zone option[value="America/Chicago"][selected]|)

      {:ok, user} =
        GoodBase.Accounts.update_user_preferences(user_scope_fixture(user), %{
          "time_zone" => "Asia/Tokyo"
        })

      {:ok, view2, _html} =
        conn
        |> log_in_user(user)
        |> put_connect_params(%{"time_zone" => "Europe/Paris"})
        |> live(path)

      assert has_element?(view2, ~s|#digest-time-zone option[value="Asia/Tokyo"][selected]|)
    end

    test "saves a weekly schedule and shows the next send", ctx do
      {:ok, view, _html} = live(ctx.conn, ctx.path)

      view |> form("#digest-form", digest: %{cadence: "weekly"}) |> render_change()

      view
      |> form("#digest-form",
        digest: %{
          cadence: "weekly",
          weekday: "5",
          send_time: "16:00",
          time_zone: "America/Chicago"
        }
      )
      |> render_submit()

      assert render(view) =~ "Digest schedule saved."
      assert has_element?(view, "#digest-next-send", "Friday")
      assert has_element?(view, "#digest-next-send", "at 16:00 (America/Chicago)")

      assert %{cadence: :weekly, weekday: 5, send_time: ~T[16:00:00]} = stored_digest(ctx)
      assert has_element?(view, ~s|#digest-send-time option[value="16:00"][selected]|)
    end

    test "an invalid send time shows the error and saves nothing", ctx do
      {:ok, view, _html} = live(ctx.conn, ctx.path)

      render_submit(view, "save_digest", %{"digest" => %{"send_time" => "07:10"}})

      assert render(view) =~ "Check the digest schedule and save again."
      assert render(view) =~ "must be on a quarter hour"
      assert stored_digest(ctx) == nil
    end

    test "turning digests off updates the status and the kind hints", ctx do
      {:ok, _} =
        Notifications.update_preferences(account_scope_fixture(ctx.user, ctx.account), [
          %{kind: "fixture:ping", channel: :email, delivery: :digest}
        ])

      {:ok, view, _html} = live(ctx.conn, ctx.path)
      assert has_element?(view, "#kind-fixture-ping-digest-hint", "Sent in your digest.")
      refute render(view) =~ "Digest emails start in a later release"

      view |> form("#digest-form", digest: %{enabled: "false"}) |> render_submit()

      assert has_element?(view, "#digest-off", "Digests are off.")
      assert has_element?(view, "#kind-fixture-ping-digest-hint", "show only in the app")
      assert %{enabled: false} = stored_digest(ctx)
    end
  end
end
