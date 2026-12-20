defmodule GoodBaseWeb.ServiceAccountAccessTest do
  use GoodBaseWeb.ConnCase, async: true
  alias GoodBase.{Accounts, Credentials, Oauth}
  alias GoodBase.Accounts.{Scope, ServiceAccount, User}
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Policy
  alias GoodBaseWeb.Api.V1.SocketTokenController
  alias GoodBaseWeb.ApiAccess

  test "a service UUID is neither a login nor an API credential" do
    id = Ecto.UUID.generate()
    refute Accounts.get_user_by_email_and_password(id, id)

    assert {:error, :invalid_token} =
             Credentials.authenticate_bearer(id, channel: :api, resource: Oauth.api_url())
  end

  test "even a user-scoped socket exchange and permissionless MCP tool reject mixed identities",
       %{conn: conn} do
    service = %ServiceAccount{id: Ecto.UUID.generate()}
    admin = %User{id: Ecto.UUID.generate(), superadmin: true}
    rules = %{"read" => Rule.new("mcp", :read, nil)}
    body = %{"method" => "tools/call", "id" => 1, "params" => %{"name" => "read"}}

    for scope <- [
          %Scope{service_account: service},
          %Scope{
            user: admin,
            service_account: service,
            admin_api_key: %{id: "key", cross_account: true}
          },
          %Scope{user: admin, execution: %{}},
          %Scope{user: admin, service_credential: %{scopes: ["api:read"]}},
          %Scope{
            user: admin,
            service_account: service,
            service_credential: %{scopes: ["api:read"]}
          }
        ] do
      refute Scope.superadmin?(scope)
      refute Scope.admin_api_key?(scope)
      assert {:error, [_]} = Policy.authorize_permissions(rules, body, scope)

      denied =
        conn
        |> Phoenix.Controller.put_format("json")
        |> Plug.Conn.put_private(:phoenix_controller, SocketTokenController)
        |> Plug.Conn.put_private(:phoenix_action, :create)
        |> Plug.Conn.assign(:current_scope, scope)
        |> Plug.Conn.assign(:current_oauth_token, %{scopes: ["api:read"]})
        |> ApiAccess.call([])

      assert denied.halted
      assert denied.status == 401
    end
  end
end
