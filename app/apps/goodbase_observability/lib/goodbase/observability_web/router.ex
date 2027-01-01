defmodule GoodBase.ObservabilityWeb.Router do
  @moduledoc "Installation-only invitation report."
  use GoodBaseWeb.BrowserRouter

  admin_scope GoodBase.ObservabilityWeb do
    live("/observability", AdminLive, :index)
  end
end
