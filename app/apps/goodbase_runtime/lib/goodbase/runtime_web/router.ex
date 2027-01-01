defmodule GoodBase.RuntimeWeb.Router do
  @moduledoc "The superadmin page that approves logins for production reads."
  use GoodBaseWeb.BrowserRouter

  admin_scope GoodBase.RuntimeWeb do
    live("/runtime", AccessLive, :index)
  end
end
