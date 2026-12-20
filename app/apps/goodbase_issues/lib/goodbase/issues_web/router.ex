defmodule GoodBase.IssuesWeb.Router do
  @moduledoc """
  Admin browser routes for `apps/goodbase_issues`, mounted via
  `config :goodbase_web, :extra_browser_routers`.
  """
  use GoodBaseWeb.BrowserRouter

  admin_scope GoodBase.IssuesWeb.Admin do
    live "/errors", ErrorsLive.Index, :index
    live "/errors/:id", ErrorsLive.Show, :show
  end
end
