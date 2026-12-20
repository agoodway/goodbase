defmodule GoodBaseWeb.OauthNativeTest do
  use GoodBaseWeb.ConnCase, async: false

  @moduletag :oauth

  import GoodBase.AccountsFixtures
  import GoodBaseWeb.OauthFlow
  import Phoenix.LiveViewTest

  alias GoodBase.Oauth

  @client_id "44444444-4444-4444-8444-444444444444"
  @ios_callback "org.goodbase.starter:/oauth/callback"

  setup do
    :ok = Oauth.Provisioning.provision()
    {verifier, challenge} = pkce_pair()

    params =
      api_authorize_params(%{
        "client_id" => @client_id,
        "redirect_uri" => @ios_callback,
        "code_challenge" => challenge,
        "state" => "ios-state"
      })

    %{user: user_fixture(), params: params, verifier: verifier}
  end

  test "iOS can authorize with S256, rotate tokens and revoke without a secret", ctx do
    uri = ctx.user |> authorize(ctx.params) |> allow_consent() |> client_redirect()
    assert URI.to_string(%{uri | query: nil}) == @ios_callback

    assert %{"state" => "ios-state", "iss" => issuer, "code" => code} =
             URI.decode_query(uri.query)

    assert issuer == Oauth.issuer()

    tokens =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "authorization_code",
        "client_id" => @client_id,
        "redirect_uri" => @ios_callback,
        "resource" => Oauth.api_url(),
        "code" => code,
        "code_verifier" => ctx.verifier
      })
      |> json_response(200)

    assert Enum.sort(String.split(tokens["scope"])) == ["api:read", "api:write"]

    rotated =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "refresh_token",
        "client_id" => @client_id,
        "resource" => Oauth.api_url(),
        "refresh_token" => tokens["refresh_token"]
      })
      |> json_response(200)

    assert rotated["refresh_token"] != tokens["refresh_token"]
    assert rotated["access_token"] != tokens["access_token"]

    api = put_req_header(build_conn(), "authorization", "Bearer #{rotated["access_token"]}")
    assert get(api, "/api/v1/accounts").status == 200

    revoke = %{"client_id" => @client_id, "token" => rotated["refresh_token"]}
    assert post(build_conn(), "/oauth/revoke", revoke).status == 200
    assert get(api, "/api/v1/accounts").status == 401
  end

  test "denial returns the error, issuer and state to the same private callback", ctx do
    conn = authorize(ctx.user, ctx.params)
    {:ok, view, _} = conn |> recycle() |> live("/oauth/consent")
    assert has_element?(view, "#oauth-consent-title", "GoodBase iOS (dev)")

    assert {:error, {:redirect, %{to: url}}} =
             view |> element("#oauth-consent-deny") |> render_click()

    assert [@ios_callback, query] = String.split(url, "?", parts: 2)

    assert URI.decode_query(query) == %{
             "error" => "access_denied",
             "state" => "ios-state",
             "iss" => Oauth.issuer()
           }
  end

  test "requires the exact callback and S256 before consent", ctx do
    for override <- [
          %{"redirect_uri" => "org.goodbase.starter://oauth/callback"},
          %{"redirect_uri" => @ios_callback <> "/other"},
          %{"redirect_uri" => @ios_callback <> "?next=foo"},
          %{"redirect_uri" => Oauth.spa_redirect_uri()},
          %{"code_challenge_method" => "plain"}
        ] do
      conn = authorize(ctx.user, Map.merge(ctx.params, override))
      assert response(conn, 400) =~ "invalid_request"
    end
  end

  @tag :mcp
  test "the native client cannot request an MCP grant", ctx do
    account = account_fixture()
    account_user_fixture(ctx.user, account, :owner)

    params = %{
      ctx.params
      | "resource" => Oauth.account_mcp_url(account.slug),
        "scope" => "mcp:read"
    }

    assert response(authorize(ctx.user, params), 400) =~ "invalid_scope"
  end
end
