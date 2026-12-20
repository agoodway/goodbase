defmodule GoodBaseWeb.RouteInventoryTest do
  @moduledoc """
  Pins which of the router's `/api/v1` routes accept service accounts. A route
  that names a permission accepts them by default, so a new one must say
  `service_account: false` or be added to a list here on purpose.

  Also calls every route as a service account that holds no permission. Routes
  of other installed apps are checked at the access plug, since an app may hide
  its routes before they reach it.
  """
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Authorization.Rule
  alias GoodBase.Credentials
  alias GoodBaseWeb.{ApiAccess, Router}

  @allowed [
    {:get, "/api/v1/me"},
    {:get, "/api/v1/accounts"},
    {:get, "/api/v1/account/profile"},
    {:get, "/api/v1/account/usage"},
    {:get, "/api/v1/account/openapi"}
  ]

  # Open to a service account that holds the permission the route names.
  @permitted [
    {:get, "/api/v1/files"},
    {:post, "/api/v1/files"},
    {:post, "/api/v1/files/presign"},
    {:get, "/api/v1/files/:id"},
    {:get, "/api/v1/files/:id/url"},
    {:post, "/api/v1/files/:id/confirm"},
    {:delete, "/api/v1/files/:id"}
  ]

  # These need no credential: the spec, its viewer, the CORS preflight and the
  # forward to other routers.
  @open [
    {:get, "/api/v1/openapi"},
    {:get, "/api/v1/docs"},
    {:options, "/api/v1/*path"},
    {:*, "/api/v1/*path"}
  ]

  defp routes do
    for route <- Router.__routes__(),
        String.starts_with?(route.path, "/api/v1/"),
        do: {route.verb, route.path}
  end

  defp request({verb, path}, token) do
    path =
      path
      |> String.split("/")
      |> Enum.map_join("/", fn
        ":" <> _ -> Ecto.UUID.generate()
        segment -> segment
      end)

    build_conn()
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> dispatch(@endpoint, verb, path, if(verb != :get, do: "{}"))
  end

  setup do
    %{
      token: service_account_api_key_fixture(account_fixture(), scopes: ["api:read", "api:write"])
    }
  end

  test "the lists name only routes that exist" do
    assert (@allowed ++ @open) -- routes() == []
  end

  test "only the listed routes accept service accounts" do
    accepting =
      for route <- Router.__routes__(),
          String.starts_with?(route.path, "/api/v1/"),
          %Rule{} = rule <- [ApiAccess.rule(route.plug, route.plug_opts)],
          Rule.accepts_service_account?(rule),
          do: {route.verb, route.path}

    assert Enum.sort(accepting) == Enum.sort(@allowed ++ @permitted)
  end

  test "a service account without permissions reaches only the listed routes", %{token: token} do
    refused = routes() -- (@allowed ++ @open)
    assert length(refused) > 30

    wrong =
      for route <- refused, (status = request(route, token).status) != 403, do: {route, status}

    assert wrong == []
  end

  test "the access plug refuses it on every other installed route", %{token: token} do
    {:ok, %{scope: scope}} = Credentials.authenticate_bearer(token, channel: :api)

    reached =
      for route <- ApiAccess.keyed_routes(),
          {route.verb, route.path} not in @allowed,
          conn =
            build_conn()
            |> Phoenix.Controller.put_format("json")
            |> Plug.Conn.put_private(:phoenix_controller, route.plug)
            |> Plug.Conn.put_private(:phoenix_action, route.plug_opts)
            |> Plug.Conn.assign(:current_scope, scope)
            |> ApiAccess.call([]),
          conn.status != 403,
          do: {route.verb, route.path}

    assert reached == []
  end

  test "it reaches each listed route", %{token: token} do
    wrong =
      for route <- @allowed, (status = request(route, token).status) != 200, do: {route, status}

    assert wrong == []
  end
end
