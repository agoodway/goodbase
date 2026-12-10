defmodule GoodBaseWeb.AccountSettingsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Authorization

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, :admin)
    %{account: account, path: ~p"/dashboard/accounts/#{account.slug}/settings"}
  end

  test "renders and saves the account's default time zone", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    assert has_element?(view, "#account-settings-form")
    assert has_element?(view, ~s|#account-time-zone-combobox[data-selected='["Etc/UTC"]']|)

    view
    |> element("#account-settings-form")
    |> render_submit(%{"account" => %{"time_zone" => "America/Chicago"}})

    assert render(view) =~ "Account settings saved."
    assert Accounts.get_account(ctx.account.id).time_zone == "America/Chicago"

    assert has_element?(
             view,
             ~s|#account-time-zone-combobox[data-selected='["America/Chicago"]']|
           )
  end

  test "offers and applies the detected browser time zone", ctx do
    {:ok, view, _html} =
      ctx.conn
      |> put_connect_params(%{"time_zone" => "Europe/Berlin"})
      |> live(ctx.path)

    assert has_element?(view, "#use-browser-time-zone", "Use detected (Europe/Berlin)")

    view |> element("#use-browser-time-zone") |> render_click()

    refute has_element?(view, "#use-browser-time-zone")
    assert has_element?(view, ~s|#account-time-zone-combobox[data-selected='["Europe/Berlin"]']|)
  end

  test "rejects an unknown or blank time zone", ctx do
    {:ok, view, _html} = live(ctx.conn, ctx.path)

    render_submit(view, "save", %{"account" => %{"time_zone" => "Mars/Olympus"}})
    assert render(view) =~ "is not a known time zone"
    assert Accounts.get_account(ctx.account.id).time_zone == "Etc/UTC"

    render_submit(view, "save", %{"account" => %{"time_zone" => ""}})
    assert render(view) =~ "is not a known time zone"
    assert Accounts.get_account(ctx.account.id).time_zone == "Etc/UTC"
  end

  test "redirects a member without account:manage and hides the sidebar link", %{conn: conn} do
    account = account_fixture(%{name: "Member Org"})
    member = user_fixture()
    account_user_fixture(member, account, :member)

    conn = log_in_user(conn, member)

    {:ok, dash, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")
    refute has_element?(dash, "#sidebar-account-settings")

    assert {:error, {:redirect, %{to: redirect_to, flash: flash}}} =
             live(conn, ~p"/dashboard/accounts/#{account.slug}/settings")

    assert redirect_to == ~p"/dashboard/accounts/#{account.slug}"
    assert flash["error"] =~ "not authorized"
  end

  test "sidebar shows the link for admins and redirects live when permission is revoked", ctx do
    owner = user_fixture()
    account_user_fixture(owner, ctx.account, :owner)
    owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, ctx.account)
    admin_role = Authorization.template_role(ctx.account.id, "admin")

    {:ok, view, _html} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#sidebar-account-settings[href='#{ctx.path}']")

    assert {:ok, _} =
             Authorization.update_role(owner_scope, admin_role.id, %{
               permissions: ["members:view"]
             })

    assert_redirect(view, ~p"/dashboard/accounts/#{ctx.account.slug}")
  end
end
