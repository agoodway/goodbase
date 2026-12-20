defmodule GoodBaseWeb.OauthRedirectMigrationTest do
  use GoodBaseWeb.MCPCase, async: false

  import GoodBase.OauthHelpers

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Oauth.Grants
  alias GoodBaseWeb.OauthFlow

  @callbacks [
    "https://chatgpt.com/connector_platform_oauth_redirect",
    "https://chatgpt.com/oauth/callback",
    "https://chat.openai.com/oauth/callback"
  ]

  test "new registrations need the exact ChatGPT callbacks in product config" do
    put_oauth_env(extra_dcr_redirects: [], runtime_dcr_redirects: [])

    for uri <- @callbacks do
      assert %{"error" => "invalid_redirect_uri"} = register(uri) |> json_response(400)
    end

    put_oauth_env(extra_dcr_redirects: @callbacks)

    for uri <- ["https://claude.ai/api/mcp/auth_callback" | @callbacks] do
      assert %{"redirect_uris" => [^uri]} = register(uri) |> json_response(201)
    end

    assert %{"error" => "invalid_redirect_uri"} =
             register("https://chatgpt.com/oauth/other") |> json_response(400)
  end

  test "removing the callbacks preserves consent, access, refresh and revocation" do
    put_oauth_env(extra_dcr_redirects: @callbacks, runtime_dcr_redirects: [])
    uri = hd(@callbacks)
    %{"client_id" => id} = register(uri) |> json_response(201)
    %{user: user, account: account} = member_with_template_role("owner")
    {:ok, scope} = Authorization.load_scope(Scope.for_user(user), account)
    {verifier, challenge} = OauthFlow.pkce_pair()
    path = "/accounts/#{account.slug}/oauth"

    params =
      OauthFlow.authorize_params(account, %{
        "client_id" => id,
        "redirect_uri" => uri,
        "code_challenge" => challenge
      })

    code =
      user
      |> OauthFlow.authorize(params, path <> "/authorize")
      |> OauthFlow.allow_consent()
      |> OauthFlow.code_from_redirect()

    tokens =
      build_conn()
      |> post(path <> "/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "client_id" => id,
        "redirect_uri" => uri,
        "code_verifier" => verifier
      })
      |> json_response(200)

    put_oauth_env(extra_dcr_redirects: [])
    assert %{"error" => "invalid_redirect_uri"} = register(uri) |> json_response(400)
    assert [%{client_id: ^id, scopes: ["mcp:read"]}] = Grants.list(scope)

    assert user
           |> OauthFlow.authorize(params, path <> "/authorize")
           |> OauthFlow.code_from_redirect()

    assert %{"result" => _} = whoami(account, tokens) |> json_response(200)

    refreshed = refresh(path, id, tokens) |> json_response(200)
    assert %{"result" => _} = whoami(account, refreshed) |> json_response(200)

    assert :ok = Grants.revoke(scope, id)
    assert Grants.list(scope) == []
    assert whoami(account, refreshed).status == 401
    assert %{"error" => "invalid_grant"} = refresh(path, id, refreshed) |> json_response(400)
  end

  defp register(uri) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post("/oauth/register", Jason.encode!(%{"redirect_uris" => [uri]}))
  end

  defp whoami(account, tokens) do
    post_mcp(build_conn(), account, tokens["access_token"], call("whoami", 1))
  end

  defp refresh(path, id, tokens) do
    post(build_conn(), path <> "/token", %{
      "grant_type" => "refresh_token",
      "client_id" => id,
      "refresh_token" => tokens["refresh_token"]
    })
  end
end
