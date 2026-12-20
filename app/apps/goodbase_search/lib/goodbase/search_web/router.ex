defmodule GoodBase.SearchWeb.Router do
  @moduledoc "Optional superadmin search operations."
  use GoodBaseWeb.BrowserRouter

  admin_scope GoodBase.SearchWeb do
    live("/search", AdminLive, :index)
  end
end
