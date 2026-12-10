defmodule GoodBaseWeb.SuperadminApiAccessTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBaseWeb.{ApiAccess, ApiSpec}

  setup do
    previous = Application.get_env(:goodbase_web, :api_router)
    Application.put_env(:goodbase_web, :api_router, UserAppWeb.SuperadminApiRouter)
    on_exit(fn -> restore_env(:api_router, previous) end)

    account = account_fixture(%{name: "Admin Test Co"})
    superadmin = superadmin_fixture()
    superadmin_au = account_user_fixture(superadmin, account, :owner)
    owner = user_fixture()
    owner_au = account_user_fixture(owner, account, :owner)

    %{superadmin_au: superadmin_au, owner_au: owner_au}
  end

  defp restore_env(key, nil), do: Application.delete_env(:goodbase_web, key)
  defp restore_env(key, val), do: Application.put_env(:goodbase_web, key, val)

  defp token(account_user, scopes) do
    {:ok, {_key, token}} = Accounts.create_api_key(account_user, %{name: "Key", scopes: scopes})
    token
  end

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  test "allows superadmin with matching scope and enforces scope separately", %{
    conn: conn,
    superadmin_au: superadmin_au
  } do
    read_token = token(superadmin_au, ["api:read"])
    write_token = token(superadmin_au, ["api:write"])

    assert conn |> api(read_token) |> get("/api/v1/admin/check") |> json_response(200) == %{
             "ok" => true
           }

    denied = conn |> api(write_token) |> get("/api/v1/admin/check")
    assert json_response(denied, 403)

    assert get_resp_header(denied, "www-authenticate") ==
             [~s|Bearer error="insufficient_scope", scope="api:read"|]

    assert conn |> api(write_token) |> post("/api/v1/admin/check", %{}) |> json_response(200) ==
             %{
               "created" => true
             }
  end

  test "refuses non-superadmin account owners even with full scopes", %{
    conn: conn,
    owner_au: owner_au
  } do
    full_token = token(owner_au, ["api:read", "api:write"])

    assert conn |> api(full_token) |> get("/api/v1/admin/check") |> json_response(403)
    assert conn |> api(full_token) |> post("/api/v1/admin/check", %{}) |> json_response(403)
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
