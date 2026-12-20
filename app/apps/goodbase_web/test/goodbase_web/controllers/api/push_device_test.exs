defmodule GoodBaseWeb.PushDeviceTest do
  use GoodBaseWeb.ConnCase, async: false

  @moduletag :oauth

  import GoodBase.AccountsFixtures
  import GoodBase.NotificationsFixtures
  import GoodBaseWeb.OauthFlow
  import OpenApiSpex.TestAssertions

  alias GoodBase.Notifications.{PushDevice, PushDevices}
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.Repo
  alias GoodBaseWeb.ApiSpec

  @token String.duplicate("ab", 32)
  @new_token String.duplicate("ef", 48)

  setup do
    :ok = Provisioning.provision()
    configure_apns()
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account)
    id = Ecto.UUID.generate()

    %{
      user: user,
      account: account,
      id: id,
      path: "/api/v1/me/push-devices/#{id}"
    }
  end

  defp api(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
  end

  test "registers, refreshes, rotates and unregisters without an account header", ctx do
    token = api_access_token(ctx.user)

    body =
      Jason.encode!(%{token: String.upcase(@token), environment: "production", topic: "override"})

    assert response(put(api(token), ctx.path, body), 204) == ""
    assert response(put(api(token), ctx.path, body), 204) == ""

    assert [%PushDevice{token: @token, environment: :sandbox, topic: "test.app"} = device] =
             Repo.all(PushDevice)

    assert device.user_id == ctx.user.id
    assert device.installation_id == ctx.id
    assert response(put(api(token), ctx.path, Jason.encode!(%{token: @new_token})), 204) == ""
    PushDevices.invalidate(device)
    assert [%PushDevice{token: @new_token}] = Repo.all(PushDevice)
    assert response(delete(api(token), ctx.path), 204) == ""
    assert response(delete(api(token), ctx.path), 204) == ""
    assert Repo.all(PushDevice) == []
  end

  test "cannot steal an installation or token, or delete another user's installation", ctx do
    owner = api_access_token(ctx.user)
    other = api_access_token(user_fixture())
    body = Jason.encode!(%{token: @token})
    assert response(put(api(owner), ctx.path, body), 204) == ""
    assert response(delete(api(other), ctx.path), 204) == ""
    assert json_response(put(api(other), ctx.path, Jason.encode!(%{token: @new_token})), 409)
    new_path = "/api/v1/me/push-devices/#{Ecto.UUID.generate()}"
    assert json_response(put(api(other), new_path, body), 409)
    assert Repo.get!(PushDevice, ctx.id).user_id == ctx.user.id
    assert response(put(api(owner), new_path, body), 204) == ""
    refute Repo.get(PushDevice, ctx.id)
    assert Repo.aggregate(PushDevice, :count) == 1
  end

  test "rejects missing, malformed, query-only and oversized tokens and non-UUID IDs", ctx do
    token = api_access_token(ctx.user)

    for value <- [nil, 1, "", "a", "0x" <> @token, @token <> "f", String.duplicate("a", 1026)] do
      body = put(api(token), ctx.path, Jason.encode!(%{token: value})) |> json_response(422)
      assert_schema(body, "ValidationErrorResponse", ApiSpec.spec())
    end

    assert json_response(put(api(token), ctx.path <> "?token=#{@token}", "{}"), 422)
    assert json_response(delete(api(token), "/api/v1/me/push-devices/invalid"), 422)
    assert Repo.all(PushDevice) == []
  end

  test "requires OAuth write scope and rejects account selection and API keys", ctx do
    {_key, admin_key} = admin_api_key_fixture()

    for key <- [service_account_api_key_fixture(ctx.account), admin_key] do
      assert json_response(delete(api(key), ctx.path), 403)
    end

    assert json_response(
             delete(api(api_access_token(ctx.user, scope: "api:read")), ctx.path),
             403
           )

    conn =
      api(api_access_token(ctx.user)) |> put_req_header("x-goodbase-account", ctx.account.slug)

    assert json_response(delete(conn, ctx.path), 400)
    item = ApiSpec.spec().paths["/api/v1/me/push-devices/{installation_id}"]
    assert item.put.operationId == "registerPushDevice"
    assert item.delete.operationId == "unregisterPushDevice"

    for operation <- [item.put, item.delete] do
      assert %{"scope" => "api:write", "user_scoped" => true} = operation.extensions["x-access"]
      refute Enum.any?(operation.parameters, &(&1.in == :header))
    end
  end

  test "preferences expose optional push defaults, independent overrides and resets", ctx do
    conn =
      api(api_access_token(ctx.user)) |> put_req_header("x-goodbase-account", ctx.account.slug)

    kinds = get(conn, "/api/v1/notification-kinds") |> json_response(200)
    assert_schema(kinds, "NotificationKindListResponse", ApiSpec.spec())
    kind = Enum.find(kinds["data"], &(&1["name"] == "members:added"))
    assert kind["defaults"]["push"] == "immediate"
    path = "/api/v1/me/notification-preferences"
    prefs = get(conn, path) |> json_response(200)
    assert_schema(prefs, "NotificationPreferencesResponse", ApiSpec.spec())
    pref = Enum.find(prefs["data"], &(&1["kind"] == kind["name"]))
    assert pref["push"] == %{"delivery" => "immediate", "source" => "default"}

    for {value, status} <- [{"off", 200}, {"digest", 422}, {"immediate", 200}, {nil, 200}] do
      body = Jason.encode!(%{entries: [%{kind: kind["name"], channel: "push", delivery: value}]})
      result = patch(conn, path, body) |> json_response(status)

      if status == 200 do
        updated = Enum.find(result["data"], &(&1["kind"] == kind["name"]))

        assert updated["push"] == %{
                 "delivery" => value || "immediate",
                 "source" => if(value, do: "override", else: "default")
               }

        assert updated["in_app"] == pref["in_app"]
        assert updated["email"] == pref["email"]
      end
    end
  end
end
