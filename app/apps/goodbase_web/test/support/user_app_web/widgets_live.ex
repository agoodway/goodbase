defmodule UserAppWeb.WidgetsLive do
  @moduledoc "A user app's account page, in the dashboard layout."
  use GoodBaseWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Widgets", active_nav: :widgets)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <p id="widgets-account">{@current_account.slug}</p>
    <p :if={assigns[:hooked]} id="widgets-hooked">{Enum.join(@hooked, ",")}</p>
    """
  end
end
