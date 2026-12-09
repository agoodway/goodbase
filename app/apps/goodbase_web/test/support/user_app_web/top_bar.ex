defmodule UserAppWeb.TopBar do
  @moduledoc """
  A user app's dashboard top bar widgets, named in
  `config :goodbase_web, :dashboard_top_bar` by the tests.
  """
  use GoodBaseWeb, :html

  @doc "A plan badge for the current account."
  def plan_badge(assigns) do
    ~H"""
    <.tag :if={@current_account} id="plan-badge">Pro · {@current_account.slug}</.tag>
    """
  end

  @doc "A widget with nothing to show."
  def nothing(assigns), do: ~H""
end
