defmodule GoodBaseWeb.Admin.ApiKeysLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}

  defp api(token) do
    build_conn()
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  # An installation-wide route, for superadmin keys only.
  defp query_profiles(token),
    do: token |> api() |> post("/api/v1/admin/account-profiles/query", %{"action" => "list"})

  # An account route that cross-account keys may call.
  defp account_settings(token, account) do
    token
    |> api()
    |> put_req_header("x-goodbase-account", account.slug)
    |> get("/api/v1/account/settings")
  end

  test "redirects signed-out visitors to login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/api-keys")
  end

  test "returns 404 for non-superadmins and impersonating superadmins", %{conn: conn} do
    regular = user_fixture()

    assert_raise GoodBaseWeb.NotFoundError, fn ->
      conn |> log_in_user(regular) |> get(~p"/admin/api-keys")
    end

    superadmin = superadmin_fixture()
    conn = log_in_user(conn, superadmin)
    token_id = Accounts.session_token_id(get_session(conn, :user_token))

    {:ok, _imp} =
      Impersonation.start(Scope.for_user(superadmin), regular.id, session_token_id: token_id)

    assert_raise GoodBaseWeb.NotFoundError, fn ->
      get(conn, ~p"/admin/api-keys")
    end
  end

  test "mints installation-only and cross-account admin keys, reveals token once, and revokes", %{
    conn: conn
  } do
    superadmin = superadmin_fixture()
    account = account_fixture(%{name: "Ops Target"})
    conn = log_in_user(conn, superadmin)

    {:ok, view, _html} = live(conn, ~p"/admin/api-keys")
    assert has_element?(view, "#admin-api-keys-empty")

    # Open modal and verify defaults: 30-day expiry, read scope, unchecked cross-account.
    view |> element("#new-admin-api-key") |> render_click()
    assert has_element?(view, "#admin-api-key-modal")
    assert has_element?(view, "#admin_api_key_expires_in option[value='30'][selected]")
    assert has_element?(view, "#admin-api-key-cross-account-warning")

    # Create installation-only key.
    view
    |> form("#admin-api-key-form", %{
      api_key: %{name: "Webhook Sync", scopes: ["api:read"], expires_in: "30"}
    })
    |> render_submit()

    assert has_element?(view, "#admin-api-key-token-modal")
    html = render(view)
    [_, token] = Regex.run(~r/value="(sk_adm_[^"]+)"/, html)

    view |> element("#dismiss-admin-api-key-token") |> render_click()
    refute has_element?(view, "#admin-api-key-token-modal")

    [install_key] = Accounts.list_admin_keys(Scope.for_user(superadmin))
    assert install_key.name == "Webhook Sync"
    assert install_key.cross_account == false
    assert has_element?(view, "#admin-api-keys-#{install_key.id}")
    assert has_element?(view, "#admin-api-key-accounts-#{install_key.id}", "Installation only")

    assert token |> query_profiles() |> json_response(200)
    assert token |> account_settings(account) |> json_response(403)

    view |> element("#new-admin-api-key") |> render_click()

    view
    |> form("#admin-api-key-form", %{
      api_key: %{
        name: "Cross Account Runner",
        scopes: ["api:read", "api:write"],
        cross_account: "true",
        expires_in: "90"
      }
    })
    |> render_submit()

    assert has_element?(view, "#admin-api-key-token-modal")
    [_, cross_token] = Regex.run(~r/value="(sk_adm_[^"]+)"/, render(view))
    assert cross_token != token
    view |> element("#dismiss-admin-api-key-token") |> render_click()

    cross_key =
      superadmin
      |> Scope.for_user()
      |> Accounts.list_admin_keys()
      |> Enum.find(&(&1.name == "Cross Account Runner"))

    assert cross_key.cross_account == true
    assert has_element?(view, "#admin-api-key-accounts-#{cross_key.id}", "All active accounts")

    key_id = cross_key.id

    assert {:ok, %{id: ^key_id, cross_account: true, scopes: ["api:read", "api:write"]}} =
             Accounts.verify_admin_key(cross_token)

    assert cross_token |> query_profiles() |> json_response(200)
    settings = cross_token |> account_settings(account) |> json_response(200)
    assert settings["data"]["time_zone"] == "Etc/UTC"

    # Revoke via confirm dialog and verify token stops working.
    view |> element("#revoke-admin-#{cross_key.id}") |> render_click()
    assert has_element?(view, "#revoke-admin-key")
    view |> element("#revoke-admin-key-confirm") |> render_click()
    assert has_element?(view, "#admin-api-key-status-#{cross_key.id}", "Revoked")

    assert {:error, :token_revoked} = Accounts.verify_admin_key(cross_token)
    assert cross_token |> query_profiles() |> json_response(401)
    assert cross_token |> account_settings(account) |> json_response(401)
    assert token |> query_profiles() |> json_response(200)
    refute has_element?(view, "#revoke-admin-#{cross_key.id}")
  end

  test "keeps the form open and names the problem when a key is invalid", %{conn: conn} do
    superadmin = superadmin_fixture()
    {:ok, view, _html} = conn |> log_in_user(superadmin) |> live(~p"/admin/api-keys/new")

    html =
      view
      |> form("#admin-api-key-form", %{api_key: %{name: "No access", scopes: [""]}})
      |> render_submit()

    assert html =~ "Access pick at least one"
    assert has_element?(view, "#admin-api-key-modal")
    refute has_element?(view, "#admin-api-key-token-modal")
    assert Accounts.list_admin_keys(Scope.for_user(superadmin)) == []
  end

  test "cannot see or revoke another superadmin's admin keys", %{conn: conn} do
    admin_a = superadmin_fixture()
    admin_b = superadmin_fixture()
    {:ok, {b_key, _}} = Accounts.create_admin_key(Scope.for_user(admin_b), %{name: "B's key"})

    {:ok, view, _html} = conn |> log_in_user(admin_a) |> live(~p"/admin/api-keys")
    refute has_element?(view, "#admin-api-keys-#{b_key.id}")

    render_click(view, "revoke", %{"id" => b_key.id})

    assert {:ok, %{status: :active}} =
             Accounts.get_admin_key(Scope.for_user(admin_b), b_key.id)
  end
end
