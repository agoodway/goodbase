defmodule GoodBaseWeb.Api.V1.AccountProfilesTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AccountsFixtures
  @base "/api/v1/admin/account-profiles"
  setup do
    user = superadmin_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {_, admin} = admin_api_key_fixture(user)

    person =
      user
      |> oauth_access_token_fixture()
      |> api()
      |> put_req_header("x-goodbase-account", account.slug)

    service = account |> service_account_api_key_fixture() |> api()
    %{user: user, admin: api(admin), key: person, service: service, account: account}
  end

  defp api(key), do: put_req_header(build_conn(), "authorization", "Bearer " <> key)

  test "only admin keys may inspect, preview or apply, even for superadmins", ctx do
    person = delete_req_header(ctx.key, "x-goodbase-account")

    for conn <- [person, ctx.key, ctx.service], path <- ~w(query preview apply) do
      assert json_response(post(conn, @base <> "/" <> path, %{"action" => "list"}), 403)
    end
  end

  test "operator can recover access after disabling the profile endpoint", %{
    admin: admin,
    key: key
  } do
    op = GoodBaseWeb.ApiSpec.spec().paths["/api/v1/account/profile"].get.operationId
    cmd = %{"action" => "set_global", "key" => "api.operation." <> op, "value" => "deny"}
    %{"token" => token} = json_response(post(admin, @base <> "/preview", cmd), 200)
    assert json_response(get(key, "/api/v1/account/profile"), 200)
    assert json_response(post(admin, @base <> "/apply", Map.put(cmd, "token", token)), 200)
    assert json_response(get(key, "/api/v1/account/profile"), 403)
    assert json_response(post(admin, @base <> "/apply", Map.put(cmd, "token", token)), 409)

    assert json_response(
             post(admin, @base <> "/query", %{"action" => "list_operations", "page_size" => 1}),
             200
           )["items"]
           |> length() == 1

    assert json_response(post(admin, @base <> "/preview", %{"action" => "bad"}), 422)
    docs = get(key, "/api/v1/account/openapi")
    assert get_resp_header(docs, "cache-control") == ["private, no-store"]
    refute json_response(docs, 200)["paths"]["/api/v1/account/profile"]
    reset = Map.put(cmd, "action", "reset_global")
    %{"token" => token} = json_response(post(admin, @base <> "/preview", reset), 200)
    assert json_response(post(admin, @base <> "/apply", Map.put(reset, "token", token)), 200)
    assert json_response(get(key, "/api/v1/account/profile"), 200)
  end

  test "account views redact internal values' provenance and do not consume quota", %{
    admin: admin,
    key: key,
    service: service,
    account: account
  } do
    cmd = %{
      "action" => "set_permanent",
      "account_id" => account.id,
      "key" => "usage.api",
      "value" => 0,
      "internal" => true,
      "reason" => "operator note"
    }

    %{"token" => token} = json_response(post(admin, @base <> "/preview", cmd), 200)
    assert json_response(post(admin, @base <> "/apply", Map.put(cmd, "token", token)), 200)

    assert %{"items" => [%{"limit" => 0, "current" => 0}]} =
             json_response(get(key, "/api/v1/account/usage?key=usage.api"), 200)

    for conn <- [key, service] do
      profile = get(conn, "/api/v1/account/profile?key=usage.api")
      assert %{"items" => [%{"value" => 0}]} = json_response(profile, 200)
      refute profile.resp_body =~ "operator note"
      refute profile.resp_body =~ "source"
    end

    assert json_response(get(service, "/api/v1/account/usage"), 200)
    assert json_response(get(service, "/api/v1/account/openapi"), 200)
    assert json_response(get(service, "/api/v1/me"), 429)
    assert json_response(get(key, "/api/v1/account/profile?action=inspect_history"), 422)
  end

  test "admin reads and writes require separate grants and confirmation uses the preview key",
       ctx do
    [reader, writer] =
      for grant <- ["api:read", "api:write"] do
        {_, key} = admin_api_key_fixture(ctx.user, scopes: [grant])
        api(key)
      end

    cmd = %{"action" => "set_global", "key" => "usage.api", "value" => 7}
    query = %{"action" => "list"}
    assert json_response(post(reader, @base <> "/query", query), 200)
    assert json_response(post(writer, @base <> "/query", query), 403)
    assert json_response(post(reader, @base <> "/preview", cmd), 403)
    %{"token" => token} = json_response(post(writer, @base <> "/preview", cmd), 200)
    apply = Map.put(cmd, "token", token)
    assert json_response(post(reader, @base <> "/apply", apply), 403)
    assert json_response(post(ctx.admin, @base <> "/apply", apply), 409)
    assert json_response(post(writer, @base <> "/apply", apply), 200)
  end
end
