defmodule GoodBaseWeb.MachineGrantTest do
  use GoodBaseWeb.ConnCase, async: false
  @moduletag :oauth
  alias GoodBase.Oauth

  test "the authenticated machine receives only a configured resource and scope" do
    client = %{
      id: Ecto.UUID.generate(),
      secret: "machine-test-secret",
      scopes: ["api:read"],
      resource: Oauth.api_url()
    }

    config =
      Application.fetch_env!(:goodbase, Oauth) |> Keyword.put(:confidential_clients, [client])

    GoodBase.TestEnv.put_env_on_exit(:goodbase, Oauth, config)
    assert :ok = Oauth.Provisioning.provision()

    params = %{
      "grant_type" => "client_credentials",
      "client_id" => client.id,
      "client_secret" => client.secret,
      "resource" => client.resource,
      "scope" => "api:read"
    }

    response = post(build_conn(), "/oauth/token", params) |> json_response(200)
    assert Oauth.TokenResource.matches_value?(response["access_token"], client.resource)

    for {key, value} <- [
          {"resource", Oauth.admin_mcp_url()},
          {"scope", "api:write"},
          {"client_secret", "wrong"}
        ] do
      assert post(build_conn(), "/oauth/token", Map.put(params, key, value)).status in [400, 401]
    end
  end
end
