defmodule GoodBaseWeb.AccountProfiles.ApiExposureTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.{Catalog, Operation, Override}
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.{Repo, Usage}
  alias GoodBaseWeb.AccountProfiles.{AccountSpec, ApiOperations}
  alias GoodBaseWeb.{ApiAccess, ApiSpec, OauthFlow}

  defp credential(:person) do
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    conn = put_req_header(build_conn(), "x-goodbase-account", account.slug)
    {account.id, bearer(conn, oauth_access_token_fixture(user))}
  end

  defp credential(:service_account) do
    account = account_fixture()
    {account.id, bearer(build_conn(), service_account_api_key_fixture(account))}
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp override(id, key, value) do
    Repo.insert!(%Override{account_id: id, key: key, value: %{"value" => value}})
  end

  defmodule AliasRouter do
    use GoodBaseWeb.ApiRouter

    scope "/api/v1" do
      pipe_through :api_authenticated

      resources "/widgets", GoodBaseWeb.AccountProfiles.ApiExposureTest.WidgetController,
        only: [:update]
    end
  end

  defmodule WidgetController do
    use GoodBaseWeb, :controller
    use GoodBaseWeb.ApiAccess
    access(:update, scope: :write, permission: "members:invite")
    def update(conn, _), do: json(conn, %{})
  end

  test "a plugin module named Controller uses its enclosing module as the policy group" do
    rule = ApiAccess.rule(WidgetController, :update)

    assert %{group: "acme_native"} =
             ApiOperations.descriptor(AcmeNative.Controller, :update, rule)
  end

  test "PUT and PATCH retain their routes and share one profile key" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase_web, :api_router, AliasRouter)
    methods = for {op, _, WidgetController, :update} <- ApiOperations.entries(), do: op.method
    assert Enum.sort(methods) == ["PATCH", "PUT"]

    assert [_] =
             Enum.filter(
               Catalog.definitions(),
               &(&1.key == "api.operation.#{inspect(WidgetController)}.update")
             )
  end

  test "inventory accounts for every declared route including both plugin dispatchers" do
    assert Enum.all?(ApiAccess.keyed_routes(), fn r ->
             ApiOperations.classify(ApiAccess.rule(r.plug, r.plug_opts)) in [
               :public,
               :operator,
               :user,
               :account,
               :cross_account
             ]
           end)

    ops = ApiOperations.operations()
    assert length(ops) == length(Enum.uniq_by(ops, & &1.id))
    refute Enum.any?(ops, &(&1.path == "/api/v1/accounts"))
    assert Enum.any?(ops, &(&1.path == "/api/v1/plugins/:id/actions/:operation" and &1.write))
    assert Enum.any?(ops, &(&1.path == "/api/v1/plugins/:id/reads/:operation" and not &1.write))
  end

  for kind <- [:person, :service_account] do
    test "revocation affects a #{kind}'s existing credential, docs and only the selected account" do
      {id, conn} = credential(unquote(kind))
      {_, other} = credential(unquote(kind))
      path = "/api/v1/me"
      op = Enum.find(ApiOperations.operations(), &(&1.path == path))
      before = get(conn, path)
      assert json_response(before, 200)
      assert AccountSpec.spec(before).paths[path].get.operationId == op.id
      override(id, Operation.key(op), "deny")
      assert json_response(get(conn, path), 403)
      refute AccountSpec.spec(before).paths[path]
      assert ApiSpec.spec().paths[path].get
      assert json_response(get(other, path), 200)
      assert {:ok, %{current: 1}} = Usage.status(id, "usage.api", DateTime.utc_now())
    end
  end

  test "read-only blocks writes before metering and quota has a reset" do
    {id, conn} = credential(:person)
    override(id, "api", "read_only")
    override(id, "usage.api", 1)
    assert json_response(patch(conn, "/api/v1/me/preferences", %{}), 403)
    assert json_response(get(conn, "/api/v1/me"), 200)

    assert %{"errors" => %{"code" => "limit_exceeded", "reset" => reset}} =
             json_response(get(conn, "/api/v1/me"), 429)

    assert is_binary(reset)
  end

  @tag :oauth
  test "one OAuth credential switches tenant policies and retains account selection" do
    :ok = Provisioning.provision()
    user = user_fixture()
    a = account_fixture()
    b = account_fixture()
    account_user_fixture(user, a, :owner)
    account_user_fixture(user, b, :owner)
    token = OauthFlow.api_access_token(user, scope: "api:read")
    conn = put_req_header(build_conn(), "authorization", "Bearer #{token}")
    override(a.id, "api", "deny")
    assert json_response(get(conn, "/api/v1/accounts"), 200)

    assert json_response(
             get(put_req_header(conn, "x-goodbase-account", a.slug), "/api/v1/me"),
             403
           )

    response = get(put_req_header(conn, "x-goodbase-account", b.slug), "/api/v1/me")
    assert json_response(response, 200)
    item = AccountSpec.spec(response).paths["/api/v1/me/preferences"]
    assert item.get
    refute item.patch
  end
end
