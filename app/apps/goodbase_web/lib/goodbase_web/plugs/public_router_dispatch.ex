defmodule GoodBaseWeb.Plugs.PublicRouterDispatch do
  @moduledoc "Dispatches unmatched top-level routes without weakening upstream verified routes."
  @behaviour Plug
  alias GoodBaseWeb.RouterRegistry

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    routers = RouterRegistry.routers(:public_browser_router, :extra_public_browser_routers)
    native = RouterRegistry.registrations(:public_router)

    with true <- routers != [] or native != [],
         false <- RouterRegistry.match?(GoodBaseWeb.Router, conn),
         router when not is_nil(router) <-
           Enum.find(routers, &RouterRegistry.match?(&1, conn)) || active_router(native, conn) do
      conn |> router.call(router.init([])) |> Plug.Conn.halt()
    else
      _ -> conn
    end
  end

  defp active_router(rows, conn) do
    Enum.find_value(rows, fn row ->
      if RouterRegistry.match?(row.options.module, conn) && RouterRegistry.installation(row),
        do: row.options.module
    end)
  end
end
