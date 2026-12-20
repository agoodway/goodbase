defmodule GoodBase.SupportWeb.Routes do
  @moduledoc false
  defmacro account do
    quote do
      account_scope GoodBase.SupportWeb do
        live "/support", DashboardSupportLive.Index, :index
        live "/support/tickets/new", DashboardSupportLive.Index, :new_ticket
        live "/support/tickets/:id", DashboardSupportLive.TicketShow, :show
      end
    end
  end

  defmacro admin do
    quote do
      admin_scope GoodBase.SupportWeb.Admin do
        live "/support", TicketsLive.Index, :index
        live "/support/tickets/new", TicketsLive.Index, :new
        live "/support/tickets/:id", TicketsLive.Show, :show
        live "/support/chats", ChatsLive.Index, :index
        live "/support/chats/:id", ChatsLive.Show, :show
      end
    end
  end
end

defmodule GoodBase.SupportWeb.Router do
  @moduledoc """
  Browser router for `apps/goodbase_support`, mounting customer support pages
  under `/dashboard/accounts/:account_slug/support` and superadmin support
  screens under `/admin/support`.

  Enable by adding `support: GoodBase.SupportWeb.Router` under
  `config :goodbase_web, :extra_browser_routers`.
  """
  use GoodBaseWeb.BrowserRouter

  require GoodBase.SupportWeb.Routes, as: Routes
  Routes.account()
  Routes.admin()
end

defmodule GoodBase.SupportWeb.AccountRouter do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter
  require GoodBase.SupportWeb.Routes, as: Routes
  Routes.account()
end

defmodule GoodBase.SupportWeb.AdminRouter do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter
  require GoodBase.SupportWeb.Routes, as: Routes
  Routes.admin()
end
