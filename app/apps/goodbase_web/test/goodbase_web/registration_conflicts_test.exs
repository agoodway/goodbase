defmodule GoodBaseWeb.RegistrationConflictsTest do
  use ExUnit.Case, async: true
  alias GoodBaseWeb.{RegistrationConflicts, RouterRegistry}

  test "overlapping routes across owners give the same error in either order" do
    for {method, pattern, path} <- [
          {:get, "/items/:id", "/items/recent"},
          {:get, "/items/recent", "/items/{id}"},
          {:get, "/items/:id/edit", "/items/new/:action"},
          {:*, "/items", "/items"},
          {:get, "/items/*rest", "/items"},
          {:get, "/items/*rest", "/items/:id/history"},
          {:get, "/items/:id/*rest", "/items/new/*tail"}
        ] do
      a = %{owner: "alpha", method: method, path: "/api/v1" <> pattern}
      b = %{owner: "beta", method: :get, path: "/api/v1" <> path}

      error =
        assert_raise ArgumentError, ~r/alpha.*beta/, fn ->
          RegistrationConflicts.validate!([a, b])
        end

      assert_raise ArgumentError, error.message, fn ->
        RegistrationConflicts.validate!([b, a])
      end
    end
  end

  test "host precedence and router ordering allow overlaps but duplicate routes still fail" do
    a = %{owner: "alpha", method: :get, path: "/items/:id"}
    b = %{owner: "beta", method: :get, path: "/items/recent"}
    host = Enum.map([a, b], &Map.put(&1, :existing, true))

    assert :ok = RegistrationConflicts.validate!(host)
    assert :ok = RegistrationConflicts.validate!([a, %{b | owner: a.owner}])
    assert :ok = RegistrationConflicts.validate!([a, %{b | path: "/items/new/edit"}])
    assert :ok = RegistrationConflicts.validate!([a, %{b | path: "/other/*rest"}])

    assert_raise ArgumentError, ~r/alpha.*alpha/, fn ->
      RegistrationConflicts.validate!([a, %{a | path: "/items/:slug"}])
    end

    assert_raise ArgumentError, ~r/alpha.*gamma/, fn ->
      RegistrationConflicts.validate!([%{b | owner: "gamma", path: "/items/new"} | host])
    end
  end

  test "canonical claims conflict across owners" do
    for {a, b} <- [
          {%{method: :get, path: "/dashboard/items/:id"},
           %{method: "GET", path: "/dashboard/items/:slug/"}},
          {%{method: :post, path: "/api/v1/items/{id}"},
           %{method: "post", path: "/api/v1/items/:item"}},
          {%{operation_id: "CreateItem"}, %{operation_id: "createitem"}},
          {%{namespace: "app:Items:*"}, %{namespace: "items"}},
          {%{navigation: "items"}, %{navigation: "items"}}
        ] do
      claims = [Map.put(a, :owner, "alpha"), Map.put(b, :owner, "beta")]

      for list <- [claims, Enum.reverse(claims)] do
        assert_raise ArgumentError, ~r/alpha.*beta/, fn ->
          RegistrationConflicts.validate!(list)
        end
      end
    end

    assert :ok =
             RegistrationConflicts.validate!([
               %{owner: "x", method: :get, path: "/items"},
               %{owner: "y", method: :post, path: "/items"}
             ])
  end

  test "registry includes host routes and reserved channels" do
    for claim <- [%{method: :get, path: "/api/v1/openapi"}, %{namespace: "notifications"}] do
      assert_raise ArgumentError, ~r/host.*native/, fn ->
        RouterRegistry.validate!([Map.put(claim, :owner, "native")])
      end
    end
  end

  defmodule Router do
    use Phoenix.Router
    get "/api/v1/native/:id", GoodBaseWeb.PageController, :home
  end

  defmodule RecentRouter do
    use Phoenix.Router
    get "/api/v1/native/recent", GoodBaseWeb.PageController, :home
  end

  test "catalog admission rejects a static route shadowed by another router" do
    first = native_registration()
    second = %{first | key: "recent", options: %{first.options | module: RecentRouter}}

    assert_raise ArgumentError, ~r/acme.native.items.*acme.native.recent/, fn ->
      RouterRegistry.validate_catalog!(catalog([first, second]))
    end
  end

  defp native_registration do
    %GoodBase.Plugins.Registration{
      plugin_id: "acme.native",
      key: "items",
      kind: :api_router,
      capability: "read",
      options: %{module: Router, prefix: "/api/v1/native"}
    }
  end

  defp catalog([row | _] = rows) do
    %GoodBase.Plugins.Catalog{
      order: [row.plugin_id],
      by_id: %{row.plugin_id => %{registrations: rows}}
    }
  end

  test "OpenAPI and request lookup use the same validated candidate" do
    row = native_registration()
    c = catalog([row])
    assert :ok = RouterRegistry.validate_catalog!(c)

    GoodBase.Plugins.with_candidate(c, fn ->
      assert [^row] = RouterRegistry.registrations(:api_router)

      assert ^row =
               RouterRegistry.lookup(c, :api_router, Plug.Test.conn(:get, "/api/v1/native/1"))

      refute RouterRegistry.lookup(c, :api_router, Plug.Test.conn(:delete, "/api/v1/native/1"))
    end)
  end
end
