defmodule GoodBaseWeb.Plugs.HideRootMenuTest do
  use GoodBaseWeb.ConnCase, async: true

  alias GoodBaseWeb.Plugs.HideRootMenu

  test "marks the conn so the root layout leaves the site-wide menu out", %{conn: conn} do
    conn = HideRootMenu.call(conn, HideRootMenu.init([]))

    assert conn.assigns.root_menu == false
  end
end
