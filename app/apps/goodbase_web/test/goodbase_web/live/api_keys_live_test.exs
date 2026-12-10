defmodule GoodBaseWeb.ApiKeysLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Ecto.Query, only: [where: 2]
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey
  alias GoodBase.Repo

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture(%{name: "Acme Corp"})
    %{account: account, membership: account_user_fixture(user, account, :member)}
  end

  defp keys_path(account), do: "/dashboard/accounts/#{account.slug}/api-keys"

  defp key_fixture(membership, attrs \\ %{}) do
    {:ok, {key, _token}} = Accounts.create_api_key(membership, Enum.into(attrs, %{name: "Key"}))
    key
  end

  defp create(view, attrs) do
    view |> form("#api-key-form", %{"api_key" => attrs}) |> render_submit()
  end

  test "shows the empty state and the sidebar link", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account))

    assert has_element?(view, "#api-keys-empty")
    assert has_element?(view, ~s|#sidebar-api-keys[href="#{keys_path(ctx.account)}"]|)
    assert has_element?(view, ~s|#api-docs-link[href="/api/v1/docs"]|)
  end

  test "lists the member's own keys and nobody else's", %{conn: conn} = ctx do
    mine =
      key_fixture(ctx.membership, %{name: "Deploy script", scopes: ["api:read", "api:write"]})

    other = account_user_fixture(user_fixture(), ctx.account, :admin)
    theirs = key_fixture(other, %{name: "Someone else's"})

    {:ok, view, html} = live(conn, keys_path(ctx.account))

    assert has_element?(view, "#api-keys-#{mine.id}", "Deploy script")
    assert has_element?(view, "#api-keys-#{mine.id}", "API read and write")
    assert has_element?(view, "#api-keys-#{mine.id}", mine.token_prefix)
    assert has_element?(view, "#api-keys-#{mine.id}", "Never")
    refute has_element?(view, "#api-keys-#{theirs.id}")
    refute has_element?(view, "#account-api-keys-section")
    refute html =~ mine.token_hash
  end

  test "shows revoked and expired keys as such, without a Revoke action",
       %{conn: conn} = ctx do
    revoked = key_fixture(ctx.membership)
    {:ok, _key} = Accounts.revoke_api_key(revoked)
    expired = key_fixture(ctx.membership)
    past = DateTime.add(DateTime.utc_now(:second), -60)
    Repo.update_all(where(ApiKey, id: ^expired.id), set: [expires_at: past])

    {:ok, view, _html} = live(conn, keys_path(ctx.account))

    assert has_element?(view, "#api-key-status-#{revoked.id}", "Revoked")
    assert has_element?(view, "#api-key-status-#{expired.id}", "Expired")
    refute has_element?(view, "#revoke-#{revoked.id}")
    refute has_element?(view, "#revoke-#{expired.id}")
  end

  test "creating a key shows its token once and stores only the hash",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account))

    view |> element("#new-api-key") |> render_click()
    assert_patch(view, keys_path(ctx.account) <> "/new")

    create(view, %{
      "name" => "CI",
      "scopes" => ["", "api:read", "api:write"],
      "expires_in" => "30"
    })

    assert_patch(view, keys_path(ctx.account))

    assert [key] = Accounts.list_api_keys(ctx.membership)
    assert {key.name, key.scopes} == {"CI", ["api:read", "api:write"]}
    assert_in_delta DateTime.diff(key.expires_at, DateTime.utc_now(), :day), 30, 1

    token = view |> element("#api-key-token") |> render() |> attr("value")
    assert "sk_" <> _ = token
    assert ApiKey.hash_token(token) == key.token_hash
    assert {:ok, _key} = Accounts.verify_api_token(token)

    view |> element("#dismiss-api-key-token") |> render_click()
    refute has_element?(view, "#api-key-token")
    refute render(view) =~ token

    {:ok, _view, html} = live(conn, keys_path(ctx.account))
    refute html =~ token
  end

  test "a key reads and never expires unless asked", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account) <> "/new")
    create(view, %{"name" => "Site"})

    assert [%{scopes: ["api:read"], expires_at: nil}] = Accounts.list_api_keys(ctx.membership)
  end

  test "a key needs at least one scope", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account) <> "/new")

    html = create(view, %{"name" => "Nothing", "scopes" => [""]})

    assert html =~ "pick at least one"
    refute has_element?(view, "#api_key_scopes_api_read[checked]")
    assert Accounts.list_api_keys(ctx.membership) == []
  end

  test "a forged expiry or type does not get through", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account) <> "/new")

    render_submit(view, "save", %{
      "api_key" => %{"name" => "X", "scopes" => ["api:root"], "expires_in" => "99999"}
    })

    assert Accounts.list_api_keys(ctx.membership) == []
    assert has_element?(view, "#api-key-form")

    render_submit(view, "save", %{"api_key" => %{"name" => "X", "scopes" => ["api:root"]}})
    assert Accounts.list_api_keys(ctx.membership) == []
  end

  test "a blank name is refused with an error", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, keys_path(ctx.account) <> "/new")

    assert create(view, %{"name" => " "}) =~ "can&#39;t be blank"
    assert Accounts.list_api_keys(ctx.membership) == []
  end

  test "revoking a key stops it working", %{conn: conn} = ctx do
    {:ok, {key, token}} = Accounts.create_api_key(ctx.membership, %{name: "Old"})
    {:ok, view, _html} = live(conn, keys_path(ctx.account))

    view |> element("#revoke-#{key.id}") |> render_click()
    view |> element("#revoke-key-confirm") |> render_click()

    assert has_element?(view, "#api-key-status-#{key.id}", "Revoked")
    refute has_element?(view, "#revoke-#{key.id}")
    assert Accounts.verify_api_token(token) == {:error, :invalid_token}
  end

  test "another member's key cannot be revoked by a forged event", %{conn: conn} = ctx do
    other = account_user_fixture(user_fixture(), ctx.account, :admin)
    theirs = key_fixture(other)
    {:ok, view, _html} = live(conn, keys_path(ctx.account))

    assert render_click(view, "revoke", %{"id" => theirs.id}) =~ "API key not found."
    render_click(view, "revoke", %{"id" => %{"x" => "y"}})
    render_click(view, "revoke", %{})

    assert Repo.get!(ApiKey, theirs.id).status == :active
  end

  test "an admin sees every member's keys and can revoke any of them",
       %{conn: conn, user: user} = ctx do
    account = account_fixture(%{name: "Initech"})
    admin = account_user_fixture(user, account, :admin)
    mine = key_fixture(admin, %{name: "Mine"})
    member = account_user_fixture(user_fixture(), account, :member)
    {:ok, {theirs, token}} = Accounts.create_api_key(member, %{name: "Theirs"})
    outside = key_fixture(ctx.membership, %{name: "Other account"})

    {:ok, view, _html} = live(conn, keys_path(account))

    assert has_element?(view, "#account-api-keys-#{mine.id}", "Mine")
    assert has_element?(view, "#account-api-keys-#{theirs.id}", "Theirs")
    assert has_element?(view, "#account-api-keys-#{theirs.id}", "API read")
    refute has_element?(view, "#account-api-keys-#{outside.id}")
    refute has_element?(view, "#api-keys-#{theirs.id}")

    view |> element("#revoke-any-#{theirs.id}") |> render_click()
    view |> element("#revoke-key-confirm") |> render_click()

    assert has_element?(view, "#account-api-key-status-#{theirs.id}", "Revoked")
    assert Accounts.verify_api_token(token) == {:error, :invalid_token}
    assert render_click(view, "revoke", %{"id" => outside.id}) =~ "API key not found."
    assert Repo.get!(ApiKey, outside.id).status == :active
  end

  test "revoking another member's key re-checks api_keys:manage", %{conn: conn, user: user} do
    account = account_fixture(%{name: "Hooli"})
    admin = account_user_fixture(user, account, :admin)

    {:ok, {theirs, _token}} =
      Accounts.create_api_key(account_user_fixture(user_fixture(), account, :member), %{name: "T"})

    {:ok, view, _html} = live(conn, keys_path(account))

    # The admin loses their roles after the page loaded, without a broadcast:
    # the page's scope still says api_keys:manage.
    Repo.delete_all(where(GoodBase.Authorization.AccountUserRole, account_user_id: ^admin.id))

    render_click(view, "revoke", %{"id" => theirs.id})
    assert Repo.get!(ApiKey, theirs.id).status == :active
  end

  test "a member without api_keys:use is sent away and has no link", %{conn: conn, user: user} do
    account = account_fixture(%{name: "Globex"})
    account_user_fixture(user, account, nil)

    assert {:error, {:redirect, %{to: to}}} = live(conn, keys_path(account))
    assert to == "/dashboard/accounts/#{account.slug}"

    {:ok, view, _html} = live(conn, to)
    refute has_element?(view, "#sidebar-api-keys")
  end

  defp attr(html, name) do
    [value] = html |> LazyHTML.from_fragment() |> LazyHTML.attribute(name)
    value
  end
end
