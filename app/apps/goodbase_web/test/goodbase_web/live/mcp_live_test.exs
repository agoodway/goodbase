defmodule GoodBaseWeb.MCPLiveTest do
  use GoodBaseWeb.MCPCase, async: false

  import GoodBaseWeb.OauthFlow, only: [authorize: 2, authorize_params: 2]
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Grants

  setup :setup_mcp_account

  defp page(%{user: user, account: account}) do
    {:ok, view, _html} =
      build_conn()
      |> GoodBaseWeb.ConnCase.log_in_user(user)
      |> live("/dashboard/accounts/#{account.slug}/mcp")

    view
  end

  defp whoami_status(account, token),
    do: build_conn() |> post_mcp(account, token, call("whoami", 1)) |> Map.fetch!(:status)

  test "shows the server URL, setup snippets, the sidebar link and the tools", ctx do
    view = page(ctx)
    url = Oauth.account_mcp_url(ctx.account.slug)

    assert has_element?(view, ~s|#mcp-url[value="#{url}"]|)
    assert has_element?(view, ~s|#copy-mcp-url[data-copy-value="#{url}"]|)
    assert has_element?(view, "#mcp-clients-cursor", url)

    assert has_element?(
             view,
             ~s|#sidebar-mcp[href="/dashboard/accounts/#{ctx.account.slug}/mcp"]|
           )

    assert has_element?(view, "#mcp-tool-whoami", "Any member")
    assert has_element?(view, "#mcp-tool-allowed-add_note", "Allowed")
  end

  test "sends scripts to service accounts for a key", ctx do
    view = page(ctx)
    path = "/dashboard/accounts/#{ctx.account.slug}/service-accounts"

    assert has_element?(view, ~s|#mcp-service-accounts-link[href="#{path}"]|)
    assert has_element?(view, "#mcp-clients-api-key", "service account API key")
  end

  test "has no link to service accounts for someone who cannot open them", ctx do
    member = member_with_custom_role(permissions: ["mcp:connect"])
    refute has_element?(page(member), "#mcp-service-accounts-link")

    admin = user_fixture()
    account_user_fixture(admin, ctx.account, :owner)

    conn =
      build_conn()
      |> GoodBaseWeb.ConnCase.log_in_user(admin)
      |> post("/dashboard/accounts/#{ctx.account.slug}/impersonation", %{"user_id" => ctx.user.id})
      |> recycle()

    {:ok, view, _html} = live(conn, "/dashboard/accounts/#{ctx.account.slug}/mcp")
    assert has_element?(view, "#mcp-clients-api-key")
    refute has_element?(view, "#mcp-service-accounts-link")
  end

  test "the link to service accounts follows a role change" do
    ctx = member_with_custom_role(permissions: ["mcp:connect", "service_accounts:view"])
    view = page(ctx)
    assert has_element?(view, "#mcp-service-accounts-link")

    admin = user_fixture()
    account_user_fixture(admin, ctx.account, :owner)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(admin), ctx.account)
    {:ok, _} = Authorization.update_role(scope, ctx.role.id, %{permissions: ["mcp:connect"]})
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#mcp-service-accounts-link")
  end

  test "marks the tools the member's roles do not allow" do
    ctx = member_with_custom_role(permissions: ["mcp:connect"])
    view = page(ctx)

    assert has_element?(view, "#mcp-tool-allowed-whoami", "Allowed")
    assert has_element?(view, "#mcp-tool-allowed-add_note", "Not allowed")
  end

  test "a member without mcp:connect cannot open it" do
    %{user: user, account: account} = member_with_custom_role(permissions: ["members:view"])

    assert {:error, {_redirect, _}} =
             build_conn()
             |> GoodBaseWeb.ConnCase.log_in_user(user)
             |> live("/dashboard/accounts/#{account.slug}/mcp")
  end

  test "revoking a connected app ends its access to this account only", ctx do
    %{user: user, account: account, mcp: mcp} = ctx
    other = account_fixture()
    account_user_fixture(user, other, :owner)
    other_token = access_token(user, other)

    # A client that registered and remembered consent.
    client =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post(
        "/oauth/register",
        Jason.encode!(%{"client_name" => "Agent X", "redirect_uris" => [Oauth.redirect_uri()]})
      )
      |> json_response(201)

    params = authorize_params(account, %{"client_id" => client["client_id"]})
    user |> authorize(params) |> GoodBaseWeb.OauthFlow.allow_consent()

    # Used once, so Boruta caches the token before it is revoked.
    assert whoami_status(account, mcp.token) == 200

    view = page(ctx)
    local_id = Oauth.client_id()
    assert has_element?(view, "#mcp-grant-#{client["client_id"]}", "Agent X")
    assert has_element?(view, "#mcp-grant-#{local_id}", "Read and write")

    view |> element("#revoke-grant-#{local_id}") |> render_click()
    view |> element("#revoke-grant-confirm") |> render_click()

    refute has_element?(view, "#mcp-grant-#{local_id}")
    assert whoami_status(account, mcp.token) == 401
    assert whoami_status(other, other_token) == 200

    # The registered client's remembered consent goes too: it is asked again.
    view |> element("#revoke-grant-#{client["client_id"]}") |> render_click()
    view |> element("#revoke-grant-confirm") |> render_click()

    assert has_element?(view, "#mcp-grants-empty")
    assert redirected_to(authorize(user, params)) == "/oauth/consent"
  end

  test "the refresh token of a revoked app no longer works", ctx do
    %{"refresh_token" => refresh} = GoodBaseWeb.OauthFlow.token_response(ctx.user, ctx.account)
    {:ok, scope} = Authorization.load_scope(Scope.for_user(ctx.user), ctx.account)

    assert :ok = Grants.revoke(scope, Oauth.client_id())
    assert {:error, :not_found} = Grants.revoke(scope, Oauth.client_id())

    conn =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh,
        "client_id" => Oauth.client_id(),
        "resource" => Oauth.account_mcp_url(ctx.account.slug)
      })

    assert json_response(conn, 400)["error"] == "invalid_grant"
  end
end
