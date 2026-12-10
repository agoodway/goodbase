defmodule GoodBase.AnalyticsWeb.Head do
  @moduledoc """
  The browser client's script tags, in the root layout's `<head>`
  (`config :goodbase_web, :root_head`). The client records a page view on
  load and on every LiveView navigation, and sends it to `/ga/t`.

  A page that impersonates a user gets no client, so the support person's
  browsing records nothing.
  """
  use Phoenix.Component

  alias GoodBase.Accounts.Scope

  @doc "Loads GoodAnalytics' browser client and starts it, unless the scope impersonates."
  attr(:current_scope, :any, default: nil)
  attr(:current_account, :any, default: nil)

  def script(assigns) do
    ~H"""
    <script :if={!Scope.impersonating?(@current_scope)} defer src="/ga/js/good-analytics.js">
    </script>
    <script :if={!Scope.impersonating?(@current_scope)}>
      window.addEventListener("DOMContentLoaded", () => {
        window.GoodAnalytics && window.GoodAnalytics.init({endpoint: "/ga/t"});
      });
    </script>
    """
  end
end
