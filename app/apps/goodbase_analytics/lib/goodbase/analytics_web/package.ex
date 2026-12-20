defmodule GoodBase.AnalyticsWeb.AccountRouter do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  account_scope GoodBase.AnalyticsWeb do
    live("/analytics", AccountLive, :index)
  end
end

defmodule GoodBase.AnalyticsWeb.AdminRouter do
  @moduledoc false
  use GoodBaseWeb.BrowserRouter

  admin_scope GoodBase.AnalyticsWeb do
    live("/analytics", AdminLive, :index)
  end
end

defmodule GoodBase.AnalyticsWeb.Tracking do
  @moduledoc false
  @behaviour Plug
  alias GoodAnalytics.Core.Tracking.Plug, as: Tracking

  @impl true
  def init(_), do: Tracking.init(referrer_policy: false)
  @impl true
  defdelegate call(conn, opts), to: Tracking
end

defmodule GoodBase.AnalyticsWeb.Scripts do
  @moduledoc false
  @behaviour Plug
  @impl true
  def init(_),
    do:
      Plug.Static.init(
        at: "/ga/js",
        from: {:good_analytics, "priv/static/js"},
        only: ~w(good-analytics.js thumbmark.js vendor)
      )

  @impl true
  defdelegate call(conn, opts), to: Plug.Static
end
