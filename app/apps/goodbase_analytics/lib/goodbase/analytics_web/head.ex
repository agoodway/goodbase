defmodule GoodBase.AnalyticsWeb.Head do
  @moduledoc """
  The browser client's script tags, in the root layout's `<head>`
  (`config :goodbase_web, :root_head`). The client records a page view on
  load and on every LiveView navigation, and sends it to `/ga/t`.
  """
  use Phoenix.Component

  @doc "Loads GoodAnalytics' browser client and starts it."
  def script(assigns) do
    ~H"""
    <script defer src="/ga/js/good-analytics.js">
    </script>
    <script>
      window.addEventListener("DOMContentLoaded", () => {
        window.GoodAnalytics && window.GoodAnalytics.init({endpoint: "/ga/t"});
      });
    </script>
    """
  end
end
