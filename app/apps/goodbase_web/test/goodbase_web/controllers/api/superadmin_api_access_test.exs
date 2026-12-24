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

  test "validate_routes/0 accepts superadmin routes and ApiSpec emits x-access superadmin" do
    assert ApiAccess.validate_routes() == :ok

    spec = ApiSpec.spec()
    get_op = spec.paths["/api/v1/admin/check"].get

    assert get_op.extensions["x-access"] == %{
             "scope" => "api:read",
             "permission" => nil,
             "superadmin" => true
           }

    me_op = spec.paths["/api/v1/me"].get
    refute Map.has_key?(me_op.extensions["x-access"], "superadmin")
  end
end
