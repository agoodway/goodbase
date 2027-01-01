defmodule GoodBaseWeb.SuperadminApiAccessTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  setup do
    previous = Application.get_env(:goodbase_web, :api_router)
    Application.put_env(:goodbase_web, :api_router, UserAppWeb.SuperadminApiRouter)
    on_exit(fn -> restore_env(:api_router, previous) end)

    account = account_fixture(%{name: "Admin Test Co"})
    superadmin = superadmin_fixture()
    account_user_fixture(superadmin, account, :owner)
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)

    %{superadmin: superadmin, owner: owner, account: account}
  end

  defp restore_env(key, nil), do: Application.delete_env(:goodbase_web, key)
  defp restore_env(key, val), do: Application.put_env(:goodbase_web, key, val)

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  test "refuses people, superadmins included, and service accounts even with full scopes", %{
    conn: conn,
    owner: owner,
    superadmin: superadmin,
    account: account
  } do
    for token <- [
          oauth_access_token_fixture(owner),
          oauth_access_token_fixture(superadmin),
          service_account_api_key_fixture(account)
        ] do
      assert conn |> api(token) |> get("/api/v1/admin/check") |> json_response(403)
      assert conn |> api(token) |> post("/api/v1/admin/check", %{}) |> json_response(403)
    end
  end

  test "a superadmin login names any active account without joining it", %{
    conn: conn,
    owner: owner,
    account: account
  } do
    get = fn token, slug ->
      conn
      |> api(token)
      |> put_req_header("x-goodbase-account", slug)
      |> get("/api/v1/admin/account")
    end

    superadmin = superadmin_fixture()
    token = oauth_access_token_fixture(superadmin)

    assert token |> get.(account.slug) |> json_response(200) ==
             %{"account" => account.slug, "member" => false}

    assert token |> get.("missing") |> json_response(404)
    assert conn |> api(token) |> get("/api/v1/admin/account") |> json_response(400)

    # Everyone else gets one answer, whether or not the account exists.
    {_, admin_key} = admin_api_key_fixture(superadmin, cross_account: true)

    for refused <- [oauth_access_token_fixture(owner), admin_key],
        slug <- [account.slug, "missing"] do
      assert refused |> get.(slug) |> json_response(403)
    end

    assert conn
           |> api(service_account_api_key_fixture(account))
           |> get("/api/v1/admin/account")
           |> json_response(403)
  end

  test "validate_routes/0 accepts superadmin routes and ApiSpec emits x-access superadmin" do
    assert ApiAccess.validate_routes() == :ok

    spec = ApiSpec.spec()
    get_op = spec.paths["/api/v1/admin/check"].get

    assert get_op.extensions["x-access"] == %{
             "scope" => "api:read",
             "permission" => nil,
             "superadmin" => true
           }

    assert spec.paths["/api/v1/admin/account"].get.extensions["x-access"] == %{
             "scope" => "api:read",
             "permission" => nil,
             "superadmin_login" => true
           }

    me_op = spec.paths["/api/v1/me"].get
    refute Map.has_key?(me_op.extensions["x-access"], "superadmin")
  end
end
